import AppKit
import Darwin
import Foundation
import ImageIO

enum AndroidTransferError: LocalizedError {
    case bundledADBMissing
    case invalidSerial
    case invalidRemotePath
    case adbCommandFailed(String)
    case mtpOperationFailed(String)
    case mtpBusyBySystemDaemon
    case cancelled

    var errorDescription: String? {
        switch self {
        case .bundledADBMissing:
            return "Bundled ADB binary is missing from Corded.app."
        case .invalidSerial:
            return "Rejected an unsafe Android device serial identifier."
        case .invalidRemotePath:
            return "Blocked an unsafe remote media path on the Android device."
        case .adbCommandFailed(let message):
            return "ADB transfer error: \(message)"
        case .mtpOperationFailed(let message):
            return "MTP transfer error: \(message)"
        case .mtpBusyBySystemDaemon:
            return "Your Android USB storage is temporarily claimed by macOS (Photos / Image Capture). Close Photos or Image Capture, or tap Refresh—or enable ADB Turbo for direct access."
        case .cancelled:
            return "Transfer was cancelled."
        }
    }
}

struct ADBDeviceEntry: Equatable {
    let serial: String
    let state: String // "device", "unauthorized", "offline"
    let model: String
}

struct MTPStorageInspection {
    let modelName: String
    let serial: String
    let volumes: [DeviceStorageVolume]
    let rootFolders: [String]
}

/// Manages wired USB Android devices with dual ADB Turbo (primary fast mode over private local UNIX socket)
/// and MTP (automatic plug-and-play fallback via bundled libmtp/libusb).
final class AndroidDeviceManager {
    private struct TrackedProcess {
        let process: Process
        let cancelGroup: UUID?
    }

    private let processLock = NSLock()
    private let stateLock = NSLock()
    private var runningProcesses: [ObjectIdentifier: TrackedProcess] = [:]
    private var pollingTask: Task<Void, Never>?
    private var _isShuttingDown = false
    private var _hasPerformedColdADBReset = false

    private var isShuttingDown: Bool {
        get { stateLock.withLock { _isShuttingDown } }
        set { stateLock.withLock { _isShuttingDown = newValue } }
    }

    private func claimColdADBResetIfNeeded() -> Bool {
        stateLock.withLock {
            if _hasPerformedColdADBReset { return false }
            _hasPerformedColdADBReset = true
            return true
        }
    }

    private static func safeInt64(_ raw: UInt64) -> Int64 {
        raw == UInt64.max ? 0 : Int64(clamping: raw)
    }

    /// Private UNIX domain socket inside the app's sandbox temporary directory so `adb` runs 100% offline
    /// without needing any TCP/network entitlements (`com.apple.security.network.client` / `server`).
    private let adbUnixSocketPath: String

    var onADBAuthorizedDetected: ((ADBDeviceEntry) -> Void)?
    var onADBStateChanged: ((ADBConnectionState) -> Void)?

    init() {
        mtp_bridge_init()
        self.adbUnixSocketPath = SharedConstants.localADBSocketPath(suffix: "app-adb")
    }

    deinit {
        stopADBPolling()
    }

    var bundledADBURL: URL? {
        Bundle.main.url(forResource: "adb", withExtension: nil)
    }

    private var adbSocketArgument: String {
        "localfilesystem:\(adbUnixSocketPath)"
    }

    // MARK: - Smart ADB State Detection

    /// Checks connected Android devices via the bundled `adb` binary without invoking any shell.
    /// On cold launch, resets any stale `adb` daemon and waits for the fresh daemon's USB thread
    /// to finish enumerating & handshaking so an already-authorized phone launches straight into ADB Turbo.
    func checkADBDevices() async -> (entries: [ADBDeviceEntry], state: ADBConnectionState) {
        guard bundledADBURL != nil else {
            return ([], .unavailable(reason: "Bundled ADB binary unavailable"))
        }

        do {
            // On the first check after launch, clear any stale adb daemon from a prior force-quit/crash
            // so the fresh daemon performs a clean USB enumeration immediately.
            var justResetDaemon = false
            if claimColdADBResetIfNeeded() {
                _ = try? await runADBWithStderr(arguments: ["kill-server"], timeout: 2.5)
                justResetDaemon = true
            }

            var res = try await runADBWithStderr(arguments: ["devices", "-l"], timeout: 5.0)
            var entries = parseADBDevicesOutput(res.stdout)

            // Note: `adb` writes `* daemon started successfully` to STDERR, not stdout!
            let daemonJustStarted = justResetDaemon ||
                res.stderr.contains("daemon started") ||
                res.stderr.contains("daemon not running")

            if entries.isEmpty && daemonJustStarted {
                for _ in 0..<3 {
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    res = try await runADBWithStderr(arguments: ["devices", "-l"], timeout: 4.0)
                    entries = parseADBDevicesOutput(res.stdout)
                    if !entries.isEmpty { break }
                }
            }

            if let authorized = entries.first(where: { $0.state == "device" }) {
                return (entries, .authorized(serial: authorized.serial, model: authorized.model))
            }
            if let unauthorized = entries.first(where: { $0.state == "unauthorized" }) {
                return (entries, .unauthorized(serial: unauthorized.serial))
            }
            return (entries, .mtpOnly)
        } catch AndroidTransferError.bundledADBMissing {
            return ([], .unavailable(reason: "Bundled ADB binary is missing."))
        } catch AndroidTransferError.cancelled {
            return ([], .mtpOnly)
        } catch {
            return ([], .unavailable(reason: error.localizedDescription))
        }
    }

    /// Detects Android devices across both ADB Turbo and MTP fallback.
    func discoverAndroidDevices(preferADBTurbo: Bool) async -> (devices: [ConnectedDevice], adbState: ADBConnectionState) {
        let adbResult = preferADBTurbo
            ? await checkADBDevices()
            : (entries: [ADBDeviceEntry](), state: ADBConnectionState.mtpOnly)
        let authorizedADB = adbResult.entries.filter { $0.state == "device" }

        if preferADBTurbo && !authorizedADB.isEmpty {
            mtp_bridge_close_active_session()
            let devices = authorizedADB.map { entry in
                ConnectedDevice(
                    id: "android-adb-\(entry.serial)",
                    name: entry.model.isEmpty ? "Android Phone" : entry.model,
                    model: entry.model.isEmpty ? "Android Device" : entry.model,
                    serial: entry.serial,
                    kind: .android,
                    transport: .adbTurbo,
                    rootFolders: ["DCIM", "Pictures", "Movies", "Download"]
                )
            }
            return (devices, adbResult.state)
        }

        let mtpDevices = await detectMTPDevices()
        if !mtpDevices.isEmpty {
            return (mtpDevices, adbResult.state)
        }

        if preferADBTurbo, let unauth = adbResult.entries.first(where: { $0.state == "unauthorized" }) {
            let pendingDevice = ConnectedDevice(
                id: "android-unauth-\(unauth.serial)",
                name: "Android Device (Tap Allow)",
                model: "USB Debugging Pending",
                serial: unauth.serial,
                kind: .android,
                transport: .mtpFallback
            )
            return ([pendingDevice], adbResult.state)
        }

        return ([], adbResult.state)
    }

    // MARK: - Guided Setup 1.5s Polling Loop

    func startADBPolling() {
        stopADBPolling()
        pollingTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let result = await self.checkADBDevices()
                await MainActor.run {
                    self.onADBStateChanged?(result.state)
                }
                if let authorized = result.entries.first(where: { $0.state == "device" }) {
                    mtp_bridge_close_active_session()
                    await MainActor.run {
                        self.onADBAuthorizedDetected?(authorized)
                    }
                    return
                }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }

    func stopADBPolling() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    // MARK: - Storage Inspection (< 1s)

    func inspectMTPStorage(busLocation: UInt32, devNum: UInt8) async throws -> MTPStorageInspection {
        try await Task.detached(priority: .userInitiated) {
            var modelPtr: UnsafeMutablePointer<CChar>?
            var serialPtr: UnsafeMutablePointer<CChar>?
            var storagesPtr: UnsafeMutablePointer<MTPStorageInfoC>?
            var storageCount: Int32 = 0
            var foldersPtr: UnsafeMutablePointer<MTPFolderInfoC>?
            var folderCount: Int32 = 0

            let rc = mtp_bridge_inspect_storage(
                busLocation,
                devNum,
                &modelPtr,
                &serialPtr,
                &storagesPtr,
                &storageCount,
                &foldersPtr,
                &folderCount
            )

            defer {
                if let modelPtr { mtp_bridge_free_string(modelPtr) }
                if let serialPtr { mtp_bridge_free_string(serialPtr) }
                if let storagesPtr { mtp_bridge_free_storages(storagesPtr, storageCount) }
                if let foldersPtr { mtp_bridge_free_folders(foldersPtr, folderCount) }
            }

            guard rc == 0 else {
                throw AndroidTransferError.mtpBusyBySystemDaemon
            }

            let modelName = modelPtr.map { String(cString: $0) } ?? "Android Device"
            let serial = serialPtr.map { String(cString: $0) } ?? "mtp"

            var volumes: [DeviceStorageVolume] = []
            if let storagesPtr, storageCount > 0 {
                for i in 0..<Int(storageCount) {
                    let s = storagesPtr[i]
                    let desc = s.description.map { String(cString: $0) } ?? "Internal Storage"
                    volumes.append(DeviceStorageVolume(
                        id: s.storage_id,
                        name: desc,
                        freeBytes: Self.safeInt64(s.free_bytes),
                        totalBytes: Self.safeInt64(s.max_bytes)
                    ))
                }
            }

            var folderNames: [String] = []
            if let foldersPtr, folderCount > 0 {
                for i in 0..<Int(folderCount) {
                    let name = foldersPtr[i].name.map { String(cString: $0) } ?? ""
                    if !name.isEmpty && !folderNames.contains(name) {
                        folderNames.append(name)
                    }
                }
            }

            // Keep familiar order: DCIM, Pictures, Movies, Download first
            let preferredOrder = ["DCIM", "Pictures", "Movies", "Download", "Downloads"]
            folderNames.sort { a, b in
                let ia = preferredOrder.firstIndex(where: { $0.caseInsensitiveCompare(a) == .orderedSame }) ?? 99
                let ib = preferredOrder.firstIndex(where: { $0.caseInsensitiveCompare(b) == .orderedSame }) ?? 99
                if ia != ib { return ia < ib }
                return a.localizedCaseInsensitiveCompare(b) == .orderedAscending
            }

            return MTPStorageInspection(
                modelName: modelName,
                serial: serial,
                volumes: volumes,
                rootFolders: folderNames
            )
        }.value
    }

    func inspectADBStorage(serial: String) async -> [DeviceStorageVolume] {
        guard (try? validateADBSerial(serial)) != nil else { return [] }
        let quotedPath = SafeFileTransfer.posixShellQuote("/sdcard")
        guard let output = try? await runADB(arguments: ["-s", serial, "shell", "df", "-k", "--", quotedPath], timeout: 5.0) else {
            return []
        }
        // Parse `df -k /sdcard` — handle both single-line and line-wrapped device paths
        let lines = output.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard lines.count >= 2 else { return [] }
        let dataTokens: [String]
        let row1 = lines[1].split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        if row1.count >= 4 {
            dataTokens = row1
        } else if lines.count >= 3 {
            dataTokens = row1 + lines[2].split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        } else {
            return []
        }
        guard dataTokens.count >= 4,
              let totalKB = Int64(dataTokens[1]),
              let availKB = Int64(dataTokens[3]) else { return [] }
        return [
            DeviceStorageVolume(
                id: 1,
                name: "Internal Shared Storage",
                freeBytes: availKB * 1024,
                totalBytes: totalKB * 1024
            )
        ]
    }

    // MARK: - Progressive Media Streaming (ADB Turbo + MTP Fallback)

    /// Streams media batches progressively. Returns `true` if the scan hit MTP safety caps (15,000 items or depth 5).
    @discardableResult
    func streamMedia(
        for device: ConnectedDevice,
        folderFilter: String?,
        isCancelled: @escaping () -> Bool,
        onBatch: @escaping ([MediaItem]) -> Void
    ) async throws -> Bool {
        switch device.transport {
        case .adbTurbo:
            try await streamMediaViaADB(device: device, folderFilter: folderFilter, isCancelled: isCancelled, onBatch: onBatch)
            return false
        case .mtpFallback:
            guard let bus = device.mtpBusLocation, let dev = device.mtpDevNum else { return false }
            return try await streamMediaViaMTP(
                device: device,
                busLocation: bus,
                devNum: dev,
                folderFilter: folderFilter,
                isCancelled: isCancelled,
                onBatch: onBatch
            )
        case .imageCapture:
            return false
        }
    }

    private func streamMediaViaADB(
        device: ConnectedDevice,
        folderFilter: String?,
        isCancelled: @escaping () -> Bool,
        onBatch: @escaping ([MediaItem]) -> Void
    ) async throws {
        try validateADBSerial(device.serial)

        let roots: [String]
        if let folderFilter, !folderFilter.isEmpty {
            let safeFolder = SafeFileTransfer.sanitizeFilename(folderFilter)
            roots = ["/sdcard/\(safeFolder)"]
        } else {
            // Dynamically discover user media folders on /sdcard (including custom folders like Recordings)
            // while skipping internal Android system folders, falling back to the 4 defaults.
            let defaultRoots = ["/sdcard/DCIM", "/sdcard/Pictures", "/sdcard/Movies", "/sdcard/Download"]
            let excluded: Set<String> = ["android", "alarms", "notifications", "ringtones", "podcasts", "audiobooks"]
            let priority = ["DCIM", "Pictures", "Movies", "Download", "Downloads", "Recordings", "Documents"]
            if let rootListing = try? await runADB(arguments: ["-s", device.serial, "shell", "ls", "-1L", "--", SafeFileTransfer.posixShellQuote("/sdcard")], timeout: 5.0) {
                let discovered = rootListing
                    .components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty && !$0.hasPrefix(".") && !excluded.contains($0.lowercased()) }
                    .sorted { a, b in
                        let ia = priority.firstIndex(where: { $0.caseInsensitiveCompare(a) == .orderedSame }) ?? 99
                        let ib = priority.firstIndex(where: { $0.caseInsensitiveCompare(b) == .orderedSame }) ?? 99
                        if ia != ib { return ia < ib }
                        return a.localizedStandardCompare(b) == .orderedAscending
                    }
                    .map { "/sdcard/\($0)" }
                roots = discovered.isEmpty ? defaultRoots : discovered
            } else {
                roots = defaultRoots
            }
        }

        var seenPaths = Set<String>()
        for root in roots {
            if isCancelled() { return }
            let quotedRoot = SafeFileTransfer.posixShellQuote(root)
            let output = (try? await runADB(arguments: ["-s", device.serial, "shell", "ls", "-lnRL", "--", quotedRoot], timeout: 15.0)) ?? ""
            let folderLabel = URL(fileURLWithPath: root).lastPathComponent
            let parsed = parseRecursiveLSOutput(
                output,
                defaultRoot: root,
                folderLabel: folderLabel,
                deviceID: device.id,
                serial: device.serial
            )
            let unique = parsed.filter { item in
                guard let path = item.remotePath else { return false }
                return seenPaths.insert(path).inserted
            }
            if !unique.isEmpty {
                onBatch(unique)
            }
        }
    }

    private final class MTPStreamContext {
        let deviceID: String
        let busLocation: UInt32
        let devNum: UInt8
        let isCancelled: () -> Bool
        let onBatch: ([MediaItem]) -> Void

        init(deviceID: String, busLocation: UInt32, devNum: UInt8, isCancelled: @escaping () -> Bool, onBatch: @escaping ([MediaItem]) -> Void) {
            self.deviceID = deviceID
            self.busLocation = busLocation
            self.devNum = devNum
            self.isCancelled = isCancelled
            self.onBatch = onBatch
        }
    }

    private func streamMediaViaMTP(
        device: ConnectedDevice,
        busLocation: UInt32,
        devNum: UInt8,
        folderFilter: String?,
        isCancelled: @escaping () -> Bool,
        onBatch: @escaping ([MediaItem]) -> Void
    ) async throws -> Bool {
        let rc: Int32 = await Task.detached(priority: .userInitiated) {
            let ctx = MTPStreamContext(
                deviceID: device.id,
                busLocation: busLocation,
                devNum: devNum,
                isCancelled: isCancelled,
                onBatch: onBatch
            )
            let unmanaged = Unmanaged.passRetained(ctx)
            defer { unmanaged.release() }

            let callback: MTPBridgeMediaBatchCallback = { filesPtr, count, rawCtx in
                guard let rawCtx, let filesPtr, count > 0 else { return 0 }
                let context = Unmanaged<MTPStreamContext>.fromOpaque(rawCtx).takeUnretainedValue()
                if context.isCancelled() { return 1 }

                var batch: [MediaItem] = []
                batch.reserveCapacity(Int(count))

                for idx in 0..<Int(count) {
                    let entry = filesPtr[idx]
                    let rawName = entry.filename.map { String(cString: $0) } ?? "MTP_\(entry.item_id)"
                    let folder = entry.folder_name.map { String(cString: $0) } ?? "Storage"
                    let safeName = SafeFileTransfer.sanitizeFilename(rawName)
                    let kind: SharedMediaKind = entry.is_video ? .video : .photo
                    let date = entry.modification_date > 0
                        ? Date(timeIntervalSince1970: TimeInterval(entry.modification_date))
                        : Date()

                    batch.append(MediaItem(
                        id: "\(context.deviceID)-mtp-\(entry.item_id)",
                        deviceID: context.deviceID,
                        filename: rawName,
                        sanitizedFilename: safeName,
                        remotePath: nil,
                        mtpObjectID: entry.item_id,
                        kind: kind,
                        fileSize: AndroidDeviceManager.safeInt64(entry.filesize),
                        creationDate: date,
                        source: .androidMTP(busLocation: context.busLocation, devNum: context.devNum),
                        folderName: folder
                    ))
                }

                if !batch.isEmpty {
                    context.onBatch(batch)
                }
                return context.isCancelled() ? 1 : 0
            }

            if let folderFilter, !folderFilter.isEmpty {
                return folderFilter.withCString { cFolder in
                    mtp_bridge_stream_media(busLocation, devNum, cFolder, callback, unmanaged.toOpaque())
                }
            } else {
                return mtp_bridge_stream_media(busLocation, devNum, nil, callback, unmanaged.toOpaque())
            }
        }.value

        if rc < 0 && !isCancelled() {
            throw AndroidTransferError.mtpBusyBySystemDaemon
        }
        return rc == 1
    }

    func fetchMTPThumbnail(busLocation: UInt32, devNum: UInt8, objectID: UInt32, isPhoto: Bool) async -> NSImage? {
        await Task.detached(priority: .utility) {
            // 1. Primary path: fast native MTP GetThumb (~15 KB JPEG in ~10ms)
            var dataPtr: UnsafeMutablePointer<UInt8>?
            var size: UInt32 = 0
            let rc = mtp_bridge_get_thumbnail(busLocation, devNum, objectID, &dataPtr, &size)
            if rc == 0, let ptr = dataPtr, size > 0 {
                defer { mtp_bridge_free_bytes(ptr) }
                let data = Data(bytes: ptr, count: Int(size))
                if let img = Self.decodeThumbnailImage(from: data, maxPixelSize: 360, allowFullImageDecode: true) {
                    return img
                }
            }

            // 2. Fallback for Android photos where MTP GetThumb is unsupported or missing (e.g. Pixel Portrait / PNG):
            // read only the first 256 KB via MTP GetPartialObject and extract the embedded EXIF thumbnail.
            guard isPhoto else { return nil }
            let partialCap: UInt32 = 262_144
            var headPtr: UnsafeMutablePointer<UInt8>?
            var headSize: UInt32 = 0
            let prc = mtp_bridge_get_partial_object(busLocation, devNum, objectID, 0, partialCap, &headPtr, &headSize)
            guard prc == 0, let hPtr = headPtr, headSize > 0 else {
                return nil
            }
            defer { mtp_bridge_free_bytes(hPtr) }
            let headData = Data(bytes: hPtr, count: Int(headSize))
            return Self.decodeThumbnailImage(from: headData, maxPixelSize: 360, allowFullImageDecode: headSize < partialCap)
        }.value
    }

    private static func decodeThumbnailImage(from data: Data, maxPixelSize: Int, allowFullImageDecode: Bool) -> NSImage? {
        if let source = CGImageSourceCreateWithData(data as CFData, nil) {
            // Prefer embedded EXIF thumbnail first (works even on a 256 KB partial JPEG header!)
            let exifOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            if let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, exifOptions as CFDictionary) {
                return NSImage(cgImage: cgThumb, size: NSSize(width: cgThumb.width, height: cgThumb.height))
            }

            if allowFullImageDecode {
                let fullOptions: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
                ]
                if let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, fullOptions as CFDictionary) {
                    return NSImage(cgImage: cgThumb, size: NSSize(width: cgThumb.width, height: cgThumb.height))
                }
            }
        }
        return allowFullImageDecode ? NSImage(data: data) : nil
    }

    /// Streams an in-memory downsampled photo thumbnail directly over ADB Turbo without writing
    /// any temporary file to disk. For larger photos (> 2 MB), reads only the first 256 KB to extract
    /// the embedded EXIF thumbnail first so RAM stays minimal.
    func fetchADBPhotoThumbnail(serial: String, remotePath: String, fileSize: Int64 = 0, maxPixelSize: Int = 360) async -> NSImage? {
        guard !isShuttingDown,
              (try? validateADBSerial(serial)) != nil,
              (try? validateRemotePath(remotePath)) != nil,
              let adbURL = bundledADBURL else {
            return nil
        }

        let quotedRemotePath = SafeFileTransfer.posixShellQuote(remotePath)

        // Fast low-RAM EXIF header read (256 KB) for larger photos before falling back to full read
        if fileSize > 2_000_000 {
            let headArgs = ["-L", adbSocketArgument, "-s", serial, "exec-out", "head", "-c", "262144", "--", quotedRemotePath]
            if let img = await runADBThumbnailCommand(adbURL: adbURL, arguments: headArgs, maxPixelSize: maxPixelSize, allowFullImageDecode: false) {
                return img
            }
            // Avoid pulling huge (> 8 MB) files without EXIF thumbnails into RAM just for a grid preview
            if fileSize > 8_000_000 {
                return nil
            }
        }

        let fullArgs = ["-L", adbSocketArgument, "-s", serial, "exec-out", "cat", "--", quotedRemotePath]
        return await runADBThumbnailCommand(adbURL: adbURL, arguments: fullArgs, maxPixelSize: maxPixelSize, allowFullImageDecode: true)
    }

    private func runADBThumbnailCommand(
        adbURL: URL,
        arguments fullArgs: [String],
        maxPixelSize: Int,
        allowFullImageDecode: Bool
    ) async -> NSImage? {
        await Task.detached(priority: .utility) { [weak self] in
            guard let self, !self.isShuttingDown else { return nil }
            let process = Process()
            process.executableURL = adbURL
            process.arguments = fullArgs
            process.environment = self.offlineADBEnvironment()

            let stdoutPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = FileHandle.nullDevice

            self.trackProcess(process)
            defer { self.untrackProcess(process) }

            do {
                try process.run()
                let timeoutWork = DispatchWorkItem {
                    if process.isRunning {
                        process.terminate()
                        let pid = process.processIdentifier
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) {
                            if process.isRunning && pid > 0 { kill(pid, SIGKILL) }
                        }
                    }
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 4.0, execute: timeoutWork)
                let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                try? stdoutPipe.fileHandleForReading.close()
                process.waitUntilExit()
                timeoutWork.cancel()

                guard process.terminationStatus == 0, !data.isEmpty else { return nil }
                return Self.decodeThumbnailImage(from: data, maxPixelSize: maxPixelSize, allowFullImageDecode: allowFullImageDecode)
            } catch {
                return nil
            }
        }.value
    }

    // MARK: - Atomic Safe Downloads (ADB Turbo + MTP Fallback)

    func downloadItem(
        _ item: MediaItem,
        to destinationDirectory: URL,
        policy: DuplicateResolutionPolicy,
        cancelGroup: UUID? = nil,
        isCancelled: @escaping () -> Bool,
        progressHandler: @escaping (Int64, Int64) -> Void
    ) async throws -> (finalURL: URL, skippedAsDuplicate: Bool) {
        let precheck = try SafeFileTransfer.resolveNonOverwritingURL(
            in: destinationDirectory,
            rawFilename: item.filename,
            expectedSize: item.fileSize,
            policy: policy
        )
        if precheck.skippedAsDuplicate {
            return (precheck.url, true)
        }

        switch item.source {
        case .androidADB(let serial):
            guard let remotePath = item.remotePath else {
                throw AndroidTransferError.invalidRemotePath
            }
            return try await downloadViaADB(
                serial: serial,
                remotePath: remotePath,
                item: item,
                to: destinationDirectory,
                policy: policy,
                cancelGroup: cancelGroup,
                isCancelled: isCancelled,
                progressHandler: progressHandler
            )

        case .androidMTP(let busLocation, let devNum):
            guard let objectID = item.mtpObjectID else {
                throw AndroidTransferError.mtpOperationFailed("Missing MTP object identifier.")
            }
            return try await downloadViaMTP(
                busLocation: busLocation,
                devNum: devNum,
                objectID: objectID,
                item: item,
                to: destinationDirectory,
                policy: policy,
                isCancelled: isCancelled,
                progressHandler: progressHandler
            )

        case .iPhone:
            throw AndroidTransferError.adbCommandFailed("Unsupported source for AndroidDeviceManager.")
        }
    }

    private func downloadViaADB(
        serial: String,
        remotePath: String,
        item: MediaItem,
        to destinationDirectory: URL,
        policy: DuplicateResolutionPolicy,
        cancelGroup: UUID?,
        isCancelled: @escaping () -> Bool,
        progressHandler: @escaping (Int64, Int64) -> Void
    ) async throws -> (finalURL: URL, skippedAsDuplicate: Bool) {
        try validateADBSerial(serial)
        try validateRemotePath(remotePath)

        let partURL = try SafeFileTransfer.makeAtomicPartURL(
            in: destinationDirectory,
            sanitizedFilename: item.sanitizedFilename
        )
        let expectedSize = max(item.fileSize, 1)

        let monitorTask = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                if let attrs = try? FileManager.default.attributesOfItem(atPath: partURL.path),
                   let written = attrs[.size] as? NSNumber {
                    progressHandler(written.int64Value, expectedSize)
                }
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
        }

        do {
            if isCancelled() {
                monitorTask.cancel()
                SafeFileTransfer.cleanupPartFile(partURL)
                throw AndroidTransferError.cancelled
            }

            _ = try await runADB(
                arguments: ["-s", serial, "pull", remotePath, partURL.path],
                timeout: 3600.0,
                cancelGroup: cancelGroup,
                isCancelled: isCancelled
            )
            monitorTask.cancel()

            if isCancelled() {
                SafeFileTransfer.cleanupPartFile(partURL)
                throw AndroidTransferError.cancelled
            }

            progressHandler(expectedSize, expectedSize)

            return try SafeFileTransfer.commitAtomicPart(
                partURL: partURL,
                in: destinationDirectory,
                rawFilename: item.filename,
                expectedSize: item.fileSize,
                policy: policy
            )
        } catch {
            monitorTask.cancel()
            SafeFileTransfer.cleanupPartFile(partURL)
            throw error
        }
    }

    private final class MTPTransferContext {
        let isCancelled: () -> Bool
        let progressHandler: (Int64, Int64) -> Void

        init(isCancelled: @escaping () -> Bool, progressHandler: @escaping (Int64, Int64) -> Void) {
            self.isCancelled = isCancelled
            self.progressHandler = progressHandler
        }
    }

    private func downloadViaMTP(
        busLocation: UInt32,
        devNum: UInt8,
        objectID: UInt32,
        item: MediaItem,
        to destinationDirectory: URL,
        policy: DuplicateResolutionPolicy,
        isCancelled: @escaping () -> Bool,
        progressHandler: @escaping (Int64, Int64) -> Void
    ) async throws -> (finalURL: URL, skippedAsDuplicate: Bool) {
        let partURL = try SafeFileTransfer.makeAtomicPartURL(
            in: destinationDirectory,
            sanitizedFilename: item.sanitizedFilename
        )

        let rc: Int32 = await Task.detached(priority: .userInitiated) {
            let ctx = MTPTransferContext(isCancelled: isCancelled, progressHandler: progressHandler)
            let unmanaged = Unmanaged.passRetained(ctx)
            defer { unmanaged.release() }

            let callback: MTPBridgeProgressCallback = { sent, total, rawCtx in
                guard let rawCtx else { return 0 }
                let context = Unmanaged<MTPTransferContext>.fromOpaque(rawCtx).takeUnretainedValue()
                context.progressHandler(
                    AndroidDeviceManager.safeInt64(sent),
                    max(AndroidDeviceManager.safeInt64(total), 1)
                )
                return context.isCancelled() ? 1 : 0
            }

            return partURL.path.withCString { cPath in
                mtp_bridge_download_file(busLocation, devNum, objectID, cPath, callback, unmanaged.toOpaque())
            }
        }.value

        if isCancelled() {
            SafeFileTransfer.cleanupPartFile(partURL)
            throw AndroidTransferError.cancelled
        }

        guard rc == 0 else {
            SafeFileTransfer.cleanupPartFile(partURL)
            throw AndroidTransferError.mtpOperationFailed("libmtp returned code \(rc).")
        }

        return try SafeFileTransfer.commitAtomicPart(
            partURL: partURL,
            in: destinationDirectory,
            rawFilename: item.filename,
            expectedSize: item.fileSize,
            policy: policy
        )
    }

    // MARK: - MTP Device Detection

    private func detectMTPDevices() async -> [ConnectedDevice] {
        await Task.detached(priority: .utility) {
            var rawDevices: UnsafeMutablePointer<MTPDeviceInfoC>?
            var count: Int32 = 0
            let rc = mtp_bridge_detect_devices(&rawDevices, &count)
            guard rc == 0, let ptr = rawDevices, count > 0 else {
                return []
            }
            defer { mtp_bridge_free_devices(ptr, count) }

            var devices: [ConnectedDevice] = []
            for idx in 0..<Int(count) {
                let d = ptr[idx]
                let name = d.name.map { String(cString: $0) } ?? "Android Device"
                let model = d.model.map { String(cString: $0) } ?? "Android"
                let serial = d.serial.map { String(cString: $0) } ?? "mtp-\(d.bus_location)-\(d.devnum)"

                devices.append(ConnectedDevice(
                    id: "android-mtp-\(d.bus_location)-\(d.devnum)",
                    name: name,
                    model: model,
                    serial: serial,
                    kind: .android,
                    transport: .mtpFallback,
                    mtpBusLocation: d.bus_location,
                    mtpDevNum: d.devnum
                ))
            }
            return devices
        }.value
    }

    // MARK: - Safe Subprocess Execution & Lifecycle Hygiene

    func shutdownCleanly() {
        isShuttingDown = true
        stopADBPolling()
        mtp_bridge_request_abort_and_close(300)

        let active = processLock.withLock { () -> [Process] in
            let copy = runningProcesses.values.map(\.process)
            runningProcesses.removeAll()
            return copy
        }

        for proc in active where proc.isRunning {
            proc.terminate()
        }

        guard let adbURL = bundledADBURL else { return }
        let killProc = Process()
        killProc.executableURL = adbURL
        killProc.arguments = ["-L", adbSocketArgument, "kill-server"]
        killProc.environment = offlineADBEnvironment()
        killProc.standardOutput = FileHandle.nullDevice
        killProc.standardError = FileHandle.nullDevice
        do {
            try killProc.run()
            let deadline = Date().addingTimeInterval(0.6)
            while killProc.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.03)
            }
            if killProc.isRunning {
                killProc.terminate()
            }
        } catch {
            // Ignore cleanup errors on exit
        }
        try? FileManager.default.removeItem(atPath: adbUnixSocketPath)
    }

    /// Terminates active ADB subprocesses belonging to `cancelGroup` (or all if `nil`),
    /// ensuring cancelling a batch copy never kills concurrent Finder pulls or device probes.
    func cancelActiveADBTransfers(group cancelGroup: UUID? = nil) {
        let targets = processLock.withLock { () -> [Process] in
            runningProcesses.values.compactMap { entry in
                if let cancelGroup, entry.cancelGroup != cancelGroup {
                    return nil
                }
                return entry.process
            }
        }
        for proc in targets where proc.isRunning {
            proc.terminate()
        }
    }

    private func offlineADBEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["ADB_MDNS"] = "0"
        env["ADB_MDNS_OPENSCREEN"] = "0"
        env["ADB_MDNS_AUTO_CONNECT"] = ""
        if let adbHome = SharedConstants.sharedADBHomeURL {
            env["ANDROID_USER_HOME"] = adbHome.path
        }
        return env
    }

    private func trackProcess(_ process: Process, cancelGroup: UUID? = nil) {
        _ = processLock.withLock {
            runningProcesses[ObjectIdentifier(process)] = TrackedProcess(process: process, cancelGroup: cancelGroup)
        }
    }

    private func untrackProcess(_ process: Process) {
        _ = processLock.withLock {
            runningProcesses.removeValue(forKey: ObjectIdentifier(process))
        }
    }

    /// Executes the bundled `adb` binary over a private sandbox-local UNIX domain socket (`-L localfilesystem:...`)
    /// with an explicit argument array — zero shell interpolation, zero TCP/network usage!
    private func runADB(
        arguments: [String],
        timeout: TimeInterval,
        cancelGroup: UUID? = nil,
        isCancelled: (() -> Bool)? = nil
    ) async throws -> String {
        try await runADBWithStderr(
            arguments: arguments,
            timeout: timeout,
            cancelGroup: cancelGroup,
            isCancelled: isCancelled
        ).stdout
    }

    private func runADBWithStderr(
        arguments: [String],
        timeout: TimeInterval,
        cancelGroup: UUID? = nil,
        isCancelled: (() -> Bool)? = nil
    ) async throws -> (stdout: String, stderr: String) {
        guard !isShuttingDown else { throw AndroidTransferError.cancelled }
        if isCancelled?() == true || Task.isCancelled { throw AndroidTransferError.cancelled }
        guard let adbURL = bundledADBURL else { throw AndroidTransferError.bundledADBMissing }

        let fullArgs = ["-L", adbSocketArgument] + arguments

        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { throw AndroidTransferError.cancelled }

                let process = Process()
                process.executableURL = adbURL
                process.arguments = fullArgs
                process.environment = self.offlineADBEnvironment()

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                self.trackProcess(process, cancelGroup: cancelGroup)
                defer { self.untrackProcess(process) }

                // Re-check cancellation AFTER tracking so a concurrent cancel call can never miss this process
                if self.isShuttingDown || isCancelled?() == true || Task.isCancelled {
                    throw AndroidTransferError.cancelled
                }

                try process.run()

                // Re-check right after launch in case cancel fired between track and run
                if self.isShuttingDown || isCancelled?() == true || Task.isCancelled {
                    if process.isRunning { process.terminate() }
                }

                let timeoutWork = DispatchWorkItem {
                    if process.isRunning {
                        process.terminate()
                        let pid = process.processIdentifier
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) {
                            if process.isRunning && pid > 0 {
                                kill(pid, SIGKILL)
                            }
                        }
                    }
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timeoutWork)

                let (outData, errData) = Self.readPipesConcurrently(stdoutPipe: stdoutPipe, stderrPipe: stderrPipe)
                process.waitUntilExit()
                timeoutWork.cancel()

                let stdout = String(data: outData, encoding: .utf8) ?? ""
                let stderr = String(data: errData, encoding: .utf8) ?? ""

                if process.terminationReason == .uncaughtSignal || isCancelled?() == true {
                    throw AndroidTransferError.cancelled
                }
                if process.terminationStatus != 0 {
                    let message = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    throw AndroidTransferError.adbCommandFailed(message.isEmpty ? "Exit status \(process.terminationStatus)" : message)
                }
                return (stdout, stderr)
            }.value
        } onCancel: { [weak self] in
            if let cancelGroup {
                self?.cancelActiveADBTransfers(group: cancelGroup)
            }
        }
    }

    private static func readPipesConcurrently(stdoutPipe: Pipe, stderrPipe: Pipe) -> (Data, Data) {
        let group = DispatchGroup()
        var outData = Data()
        var errData = Data()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            try? stdoutPipe.fileHandleForReading.close()
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            try? stderrPipe.fileHandleForReading.close()
            group.leave()
        }

        group.wait()
        return (outData, errData)
    }

    // MARK: - Input Validation & Output Parsing

    private func validateADBSerial(_ serial: String) throws {
        guard !serial.isEmpty, serial.count <= 128 else {
            throw AndroidTransferError.invalidSerial
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:-")
        guard serial.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw AndroidTransferError.invalidSerial
        }
    }

    private func validateRemotePath(_ remotePath: String) throws {
        let allowedPrefixes = ["/sdcard/", "/storage/"]
        guard allowedPrefixes.contains(where: { remotePath.hasPrefix($0) }) else {
            throw AndroidTransferError.invalidRemotePath
        }
        let components = remotePath.split(separator: "/")
        guard !components.contains(".."), !components.contains(".") else {
            throw AndroidTransferError.invalidRemotePath
        }
        guard !remotePath.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw AndroidTransferError.invalidRemotePath
        }
    }

    private func parseADBDevicesOutput(_ output: String) -> [ADBDeviceEntry] {
        var results: [ADBDeviceEntry] = []
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("List of devices") || line.hasPrefix("*") {
                continue
            }
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard tokens.count >= 2 else { continue }
            let serial = tokens[0]
            let state = tokens[1]
            guard state == "device" || state == "unauthorized" || state == "offline" else { continue }

            var model = ""
            for token in tokens.dropFirst(2) {
                if token.hasPrefix("model:") {
                    model = String(token.dropFirst("model:".count)).replacingOccurrences(of: "_", with: " ")
                }
            }
            results.append(ADBDeviceEntry(serial: serial, state: state, model: model))
        }
        return results
    }

    private func parseRecursiveLSOutput(
        _ output: String,
        defaultRoot: String,
        folderLabel: String,
        deviceID: String,
        serial: String
    ) -> [MediaItem] {
        var items: [MediaItem] = []
        var currentDir = defaultRoot

        let isoDF = DateFormatter()
        isoDF.locale = Locale(identifier: "en_US_POSIX")
        isoDF.dateFormat = "yyyy-MM-dd HH:mm"

        let bsdYearDF = DateFormatter()
        bsdYearDF.locale = Locale(identifier: "en_US_POSIX")
        bsdYearDF.dateFormat = "MMM dd yyyy"

        let bsdTimeDF = DateFormatter()
        bsdTimeDF.locale = Locale(identifier: "en_US_POSIX")
        bsdTimeDF.dateFormat = "MMM dd HH:mm yyyy"
        let currentYear = Calendar.current.component(.year, from: Date())

        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .newlines)
            if line.isEmpty || line.hasPrefix("total ") { continue }

            if line.hasSuffix(":") && line.hasPrefix("/") {
                currentDir = String(line.dropLast())
                continue
            }

            guard line.hasPrefix("-") else { continue }

            let parts = splitLSFields(line, maxFields: 8)
            guard parts.count == 8 else { continue }

            let size = Int64(parts[4]) ?? 0
            let parsedDate: Date
            let rawName: String

            if let iso = isoDF.date(from: "\(parts[5]) \(parts[6])") {
                parsedDate = iso
                rawName = parts[7]
            } else {
                // BusyBox / older Android format: `MMM dd HH:mm filename` or `MMM dd yyyy filename` (9 fields)
                let bsdParts = splitLSFields(line, maxFields: 9)
                guard bsdParts.count == 9 else { continue }
                rawName = bsdParts[8]
                let m = bsdParts[5]
                let d = bsdParts[6]
                let ty = bsdParts[7]
                if ty.contains(":") {
                    parsedDate = bsdTimeDF.date(from: "\(m) \(d) \(ty) \(currentYear)") ?? Date()
                } else {
                    parsedDate = bsdYearDF.date(from: "\(m) \(d) \(ty)") ?? Date()
                }
            }

            guard !rawName.hasPrefix(".") else { continue }
            guard let kind = SafeFileTransfer.classifyMediaKind(filename: rawName) else { continue }

            let remotePath = currentDir.hasSuffix("/") ? "\(currentDir)\(rawName)" : "\(currentDir)/\(rawName)"
            guard (try? validateRemotePath(remotePath)) != nil else { continue }

            let safeName = SafeFileTransfer.sanitizeFilename(rawName)

            items.append(MediaItem(
                id: "\(deviceID)-adb-\(remotePath)",
                deviceID: deviceID,
                filename: rawName,
                sanitizedFilename: safeName,
                remotePath: remotePath,
                mtpObjectID: nil,
                kind: kind,
                fileSize: size,
                creationDate: parsedDate,
                source: .androidADB(serial: serial),
                folderName: folderLabel
            ))
        }

        return items
    }

    private func splitLSFields(_ line: String, maxFields: Int) -> [String] {
        var result: [String] = []
        var idx = line.startIndex
        let end = line.endIndex

        while idx < end && result.count < maxFields - 1 {
            while idx < end && (line[idx] == " " || line[idx] == "\t") {
                idx = line.index(after: idx)
            }
            guard idx < end else { break }
            let start = idx
            while idx < end && line[idx] != " " && line[idx] != "\t" {
                idx = line.index(after: idx)
            }
            result.append(String(line[start..<idx]))
        }

        // Advance past exactly one whitespace separator before the filename so leading spaces are preserved.
        if idx < end && (line[idx] == " " || line[idx] == "\t") {
            idx = line.index(after: idx)
        }
        if idx < end {
            result.append(String(line[idx..<end]))
        }
        return result
    }
}
