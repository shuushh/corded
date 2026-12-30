import AppKit
import Foundation
import ImageCaptureCore
import UniformTypeIdentifiers

enum IPhoneTransferError: LocalizedError {
    case deviceNotConnected
    case fileNotFound
    case downloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .deviceNotConnected:
            return "The iPhone is no longer connected over USB."
        case .fileNotFound:
            return "The requested photo or video is no longer available on the iPhone."
        case .downloadFailed(let message):
            return "iPhone transfer failed: \(message)"
        }
    }
}

final class IPhoneDeviceManager: NSObject {
    private var browser: ICDeviceBrowser!
    private var camerasByID: [String: ICCameraDevice] = [:]
    private var cameraFilesByID: [String: [String: ICCameraFile]] = [:]
    private var mediaByDeviceID: [String: [MediaItem]] = [:]
    private var lockedStateByDeviceID: [String: Bool] = [:]
    private var pendingReopenDeviceIDs: Set<String> = []
    private var catalogReadyDeviceIDs: Set<String> = []
    private var loadingCatalogDeviceIDs: Set<String> = []
    private var consecutiveNoApplePolls = 0

    var onDevicesChanged: (([ConnectedDevice]) -> Void)?
    var onMediaUpdated: ((String, [MediaItem]) -> Void)?
    var onThumbnailReceived: ((String, NSImage) -> Void)?
    var onThumbnailFailed: ((String) -> Void)?
    var onCatalogLoadingChanged: ((String, Bool) -> Void)?
    var onSessionError: ((String?) -> Void)?

    private struct PendingICDownload {
        let deviceID: String
        let camera: ICCameraDevice
        let file: ICCameraFile
        let stagingDir: URL
        let continuation: CheckedContinuation<URL, Error>
    }

    private var activeDownload: PendingICDownload?
    private var queuedDownloads: [PendingICDownload] = []
    private var isBrowsing = false
    private var pendingIngestByDeviceID: [String: (camera: ICCameraDevice, items: [ICCameraItem])] = [:]
    private var pendingIngestWorkByDeviceID: [String: DispatchWorkItem] = [:]

    override init() {
        super.init()
        browser = makeBrowser()
    }

    private func makeBrowser() -> ICDeviceBrowser {
        let b = ICDeviceBrowser()
        b.delegate = self
        let maskRaw = ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue
        b.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue: maskRaw) ?? .camera
        return b
    }

    /// Lazily starts `ICDeviceBrowser` the first time an Apple mobile USB device (VID 0x05AC) is connected.
    /// Once started, we intentionally keep `ICDeviceBrowser` running across unplug/replug cycles because
    /// macOS `ImageCaptureCore` does not reliably re-deliver `didAddDevice` when a stopped browser is restarted
    /// after `ICDeviceHardwareHandler` has already received the device notification.
    func syncUSBPresence(hasAppleMobileDevice: Bool) {
        if hasAppleMobileDevice {
            consecutiveNoApplePolls = 0
            if !isBrowsing {
                isBrowsing = true
                browser.start()
            }
            adoptAnyMissingBrowserDevices()
        } else {
            consecutiveNoApplePolls += 1
            // Fallback cleanup if a device vanished without a didRemove callback,
            // while keeping `browser` running so subsequent replugs are caught immediately.
            if consecutiveNoApplePolls >= 2 && !camerasByID.isEmpty {
                clearDisconnectedCamerasWithoutStoppingBrowser()
            }
        }
    }

    /// Called when the user clicks Refresh: ensures an attached iPhone is discovered even if
    /// ImageCaptureCore missed an earlier notification, recreating the browser if needed.
    func resyncConnectedDevices(hasAppleMobileDevice: Bool) {
        guard hasAppleMobileDevice else {
            if !camerasByID.isEmpty {
                clearDisconnectedCamerasWithoutStoppingBrowser()
            }
            return
        }
        consecutiveNoApplePolls = 0
        if !isBrowsing {
            isBrowsing = true
            browser.start()
        }
        adoptAnyMissingBrowserDevices()
        if camerasByID.isEmpty {
            browser.delegate = nil
            browser.stop()
            browser = makeBrowser()
            isBrowsing = true
            browser.start()
        }
    }

    private func cancelPendingIngest(forDeviceID deviceID: String? = nil) {
        if let deviceID {
            pendingIngestWorkByDeviceID.removeValue(forKey: deviceID)?.cancel()
            pendingIngestByDeviceID.removeValue(forKey: deviceID)
        } else {
            for work in pendingIngestWorkByDeviceID.values {
                work.cancel()
            }
            pendingIngestWorkByDeviceID.removeAll()
            pendingIngestByDeviceID.removeAll()
        }
    }

    private func enqueueCameraItems(_ items: [ICCameraItem], for camera: ICCameraDevice) {
        guard !items.isEmpty else { return }
        let devID = deviceIdentifier(for: camera)
        // Flush the very first batch immediately so photos appear right away on connect
        if mediaByDeviceID[devID]?.isEmpty ?? true {
            ingestCameraItems(items, for: camera)
            return
        }
        if var existing = pendingIngestByDeviceID[devID] {
            existing.items.append(contentsOf: items)
            pendingIngestByDeviceID[devID] = existing
        } else {
            pendingIngestByDeviceID[devID] = (camera: camera, items: items)
        }
        if pendingIngestWorkByDeviceID[devID] == nil {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingIngestWorkByDeviceID.removeValue(forKey: devID)
                guard let pending = self.pendingIngestByDeviceID.removeValue(forKey: devID) else { return }
                self.ingestCameraItems(pending.items, for: pending.camera)
            }
            pendingIngestWorkByDeviceID[devID] = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.20, execute: work)
        }
    }

    private func clearDisconnectedCamerasWithoutStoppingBrowser() {
        cancelPendingIngest()
        failPendingDownloads(forDeviceID: nil, error: IPhoneTransferError.deviceNotConnected)
        for camera in camerasByID.values {
            camera.requestCloseSession()
        }
        camerasByID.removeAll()
        cameraFilesByID.removeAll()
        mediaByDeviceID.removeAll()
        lockedStateByDeviceID.removeAll()
        pendingReopenDeviceIDs.removeAll()
        catalogReadyDeviceIDs.removeAll()
        loadingCatalogDeviceIDs.removeAll()
        notifyDevicesChanged()
    }

    private func adoptAnyMissingBrowserDevices() {
        guard let devices = browser.devices, !devices.isEmpty else { return }
        var addedAny = false
        for device in devices {
            guard let camera = device as? ICCameraDevice else { continue }
            if registerCamera(camera, notifyImmediately: false) {
                addedAny = true
            }
        }
        if addedAny {
            notifyDevicesChanged()
        }
    }

    func start() {
        if mtp_bridge_has_apple_mobile_usb_device() {
            syncUSBPresence(hasAppleMobileDevice: true)
        }
    }

    func stop() {
        cancelPendingIngest()
        failPendingDownloads(forDeviceID: nil, error: IPhoneTransferError.deviceNotConnected)
        guard isBrowsing || !camerasByID.isEmpty else { return }
        for camera in camerasByID.values {
            camera.requestCloseSession()
        }
        if isBrowsing {
            browser.stop()
            isBrowsing = false
        }
        camerasByID.removeAll()
        cameraFilesByID.removeAll()
        mediaByDeviceID.removeAll()
        lockedStateByDeviceID.removeAll()
        pendingReopenDeviceIDs.removeAll()
        catalogReadyDeviceIDs.removeAll()
        loadingCatalogDeviceIDs.removeAll()
        notifyDevicesChanged()
    }

    func isLoadingCatalog(for deviceID: String) -> Bool {
        loadingCatalogDeviceIDs.contains(deviceID)
    }

    /// Forces a clean session reopen on a connected iPhone so `ptpcamerad` re-enumerates
    /// after the user unlocks the phone or taps "Trust This Computer".
    func refreshDevice(id deviceID: String) {
        guard let camera = camerasByID[deviceID] else { return }
        catalogReadyDeviceIDs.remove(deviceID)
        loadingCatalogDeviceIDs.insert(deviceID)
        onCatalogLoadingChanged?(deviceID, true)
        if camera.hasOpenSession {
            pendingReopenDeviceIDs.insert(deviceID)
            camera.requestCloseSession()
        } else {
            camera.requestOpenSession()
        }
    }

    func currentDevices() -> [ConnectedDevice] {
        camerasByID.map { id, camera in
            ConnectedDevice(
                id: id,
                name: camera.name ?? "iPhone",
                model: camera.productKind ?? "iPhone",
                serial: camera.serialNumberString ?? id,
                kind: .iPhone,
                transport: .imageCapture,
                isLockedOrPasscodeRequired: lockedStateByDeviceID[id] ?? camera.isAccessRestrictedAppleDevice,
                iCloudPhotosEnabled: camera.iCloudPhotosEnabled
            )
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func mediaItems(for deviceID: String) -> [MediaItem] {
        mediaByDeviceID[deviceID] ?? []
    }

    func requestThumbnail(for item: MediaItem) {
        guard let file = cameraFilesByID[item.deviceID]?[item.id] else { return }
        if let existing = file.thumbnail {
            let image = NSImage(cgImage: existing, size: NSSize(width: existing.width, height: existing.height))
            onThumbnailReceived?(item.id, image)
        } else {
            file.requestThumbnail()
        }
    }

    /// Performs an atomic `.part` download from an iPhone via ImageCaptureCore.
    /// Never overwrites existing files and explicitly disables delete-after-download.
    /// Cancels any in-flight or queued iPhone download immediately (e.g. when the user clicks Cancel).
    func cancelActiveDownloads() {
        let cancelWork = { [weak self] in
            guard let self else { return }
            if let current = self.activeDownload {
                current.camera.cancelDownload()
            }
            self.drainPendingDownloadsOnMain(forDeviceID: nil, error: CocoaError(.userCancelled))
        }
        if Thread.isMainThread {
            cancelWork()
        } else {
            DispatchQueue.main.async(execute: cancelWork)
        }
    }

    func downloadItem(
        _ item: MediaItem,
        to destinationDirectory: URL,
        policy: DuplicateResolutionPolicy,
        isCancelled: (() -> Bool)? = nil,
        progressHandler: @escaping (Int64, Int64) -> Void
    ) async throws -> (finalURL: URL, skippedAsDuplicate: Bool) {
        if isCancelled?() == true {
            throw CocoaError(.userCancelled)
        }
        let (camera, file): (ICCameraDevice?, ICCameraFile?) = await MainActor.run {
            (self.camerasByID[item.deviceID], self.cameraFilesByID[item.deviceID]?[item.id])
        }
        guard let camera else {
            throw IPhoneTransferError.deviceNotConnected
        }
        guard let file else {
            throw IPhoneTransferError.fileNotFound
        }

        // Pre-check exact duplicate before even starting USB read
        let precheck = try SafeFileTransfer.resolveNonOverwritingURL(
            in: destinationDirectory,
            rawFilename: item.filename,
            expectedSize: item.fileSize,
            policy: policy
        )
        if precheck.skippedAsDuplicate {
            return (precheck.url, true)
        }

        let stagingDir = destinationDirectory.appendingPathComponent(
            ".corded_ic_\(UUID().uuidString.prefix(8)).part",
            isDirectory: true
        )
        try SafeFileTransfer.ensureContained(url: stagingDir, inside: destinationDirectory)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        defer {
            try? FileManager.default.removeItem(at: stagingDir)
        }

        // Monitor bytes written inside stagingDir while ImageCaptureCore streams the file
        let expectedSize = max(item.fileSize, 1)
        let monitorTask = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                if let contents = try? FileManager.default.contentsOfDirectory(
                    at: stagingDir,
                    includingPropertiesForKeys: [.fileSizeKey]
                ), let first = contents.first,
                   let values = try? first.resourceValues(forKeys: [.fileSizeKey]),
                   let size = values.fileSize {
                    progressHandler(Int64(size), expectedSize)
                }
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
        }

        let downloadedTempURL: URL
        do {
            downloadedTempURL = try await performICDownload(deviceID: item.deviceID, camera: camera, file: file, into: stagingDir)
            monitorTask.cancel()
        } catch {
            monitorTask.cancel()
            throw error
        }

        progressHandler(expectedSize, expectedSize)

        // Move downloaded file to a top-level .part file and commit atomically without overwriting
        let partURL = try SafeFileTransfer.makeAtomicPartURL(
            in: destinationDirectory,
            sanitizedFilename: item.sanitizedFilename
        )
        do {
            try FileManager.default.moveItem(at: downloadedTempURL, to: partURL)
        } catch {
            SafeFileTransfer.cleanupPartFile(partURL)
            throw IPhoneTransferError.downloadFailed(error.localizedDescription)
        }

        return try SafeFileTransfer.commitAtomicPart(
            partURL: partURL,
            in: destinationDirectory,
            rawFilename: item.filename,
            expectedSize: item.fileSize,
            policy: policy
        )
    }

    private func performICDownload(
        deviceID: String,
        camera: ICCameraDevice,
        file: ICCameraFile,
        into stagingDir: URL
    ) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let request = PendingICDownload(
                deviceID: deviceID,
                camera: camera,
                file: file,
                stagingDir: stagingDir,
                continuation: continuation
            )
            if Thread.isMainThread {
                self.queuedDownloads.append(request)
                if self.activeDownload == nil {
                    self.startNextDownloadOnMain()
                }
            } else {
                DispatchQueue.main.async {
                    self.queuedDownloads.append(request)
                    if self.activeDownload == nil {
                        self.startNextDownloadOnMain()
                    }
                }
            }
        }
    }

    private func startNextDownloadOnMain() {
        guard activeDownload == nil else { return }
        while !queuedDownloads.isEmpty {
            let next = queuedDownloads.removeFirst()
            guard camerasByID[next.deviceID] != nil else {
                next.continuation.resume(throwing: IPhoneTransferError.deviceNotConnected)
                continue
            }
            activeDownload = next
            let options: [ICDownloadOption: Any] = [
                .downloadsDirectoryURL: next.stagingDir,
                .deleteAfterSuccessfulDownload: false,
                .overwrite: false
            ]
            next.camera.requestDownloadFile(
                next.file,
                options: options,
                downloadDelegate: self,
                didDownloadSelector: #selector(self.didDownloadFile(_:error:options:contextInfo:)),
                contextInfo: nil
            )
            return
        }
    }

    private func failPendingDownloads(forDeviceID deviceID: String?, error: Error) {
        if Thread.isMainThread {
            drainPendingDownloadsOnMain(forDeviceID: deviceID, error: error)
        } else {
            DispatchQueue.main.async {
                self.drainPendingDownloadsOnMain(forDeviceID: deviceID, error: error)
            }
        }
    }

    private func drainPendingDownloadsOnMain(forDeviceID deviceID: String?, error: Error) {
        if let current = activeDownload,
           deviceID == nil || current.deviceID == deviceID {
            activeDownload = nil
            current.continuation.resume(throwing: error)
        }

        var remaining: [PendingICDownload] = []
        for req in queuedDownloads {
            if deviceID == nil || req.deviceID == deviceID {
                req.continuation.resume(throwing: error)
            } else {
                remaining.append(req)
            }
        }
        queuedDownloads = remaining

        if activeDownload == nil {
            startNextDownloadOnMain()
        }
    }

    /// Prefer stable `persistentIDString` / `uuidString` BEFORE `serialNumberString` so the
    /// device identifier never mutates mid-session when `serialNumberString` populates after openSession.
    private func deviceIdentifier(for device: ICDevice) -> String {
        if let persistent = device.persistentIDString, !persistent.isEmpty {
            return "iphone-\(persistent)"
        }
        if let uuid = device.uuidString, !uuid.isEmpty {
            return "iphone-\(uuid)"
        }
        if let serial = device.serialNumberString, !serial.isEmpty {
            return "iphone-\(serial)"
        }
        return "iphone-\(ObjectIdentifier(device).hashValue)"
    }

    private func notifyDevicesChanged() {
        onDevicesChanged?(currentDevices())
    }

    private func ingestCameraItems(_ items: [ICCameraItem], for camera: ICCameraDevice) {
        let devID = deviceIdentifier(for: camera)
        var fileMap = cameraFilesByID[devID] ?? [:]
        var existingList = mediaByDeviceID[devID] ?? []
        var existingIDs = Set(existingList.map(\.id))

        var addedAny = false

        for item in items {
            guard let file = item as? ICCameraFile else { continue }
            let rawName = file.name ?? "IMG_\(file.hash).JPG"
            guard let kind = classifyICFile(file, filename: rawName) else { continue }

            let itemID = "\(devID)-\(rawName)-\(file.fileSize)-\(file.creationDate?.timeIntervalSince1970 ?? 0)"
            if existingIDs.contains(itemID) { continue }

            let safeName = SafeFileTransfer.sanitizeFilename(rawName)
            let mediaItem = MediaItem(
                id: itemID,
                deviceID: devID,
                filename: rawName,
                sanitizedFilename: safeName,
                remotePath: nil,
                mtpObjectID: nil,
                kind: kind,
                fileSize: Int64(file.fileSize),
                creationDate: file.creationDate ?? Date(),
                source: .iPhone(deviceID: devID)
            )
            fileMap[itemID] = file
            existingList.append(mediaItem)
            existingIDs.insert(itemID)
            addedAny = true
        }

        if addedAny || mediaByDeviceID[devID] == nil {
            if addedAny {
                existingList.sort { $0.creationDate > $1.creationDate }
            }
            cameraFilesByID[devID] = fileMap
            mediaByDeviceID[devID] = existingList
            onMediaUpdated?(devID, existingList)
        }
    }

    private func isAppleMobileCamera(_ camera: ICCameraDevice) -> Bool {
        let productKind = (camera.productKind ?? "").lowercased()
        let name = (camera.name ?? "").lowercased()
        return camera.usbVendorID == 0x05AC ||
            productKind.contains("iphone") ||
            productKind.contains("ipad") ||
            name.contains("iphone") ||
            name.contains("ipad")
    }

    @discardableResult
    private func registerCamera(_ camera: ICCameraDevice, notifyImmediately: Bool) -> Bool {
        guard isAppleMobileCamera(camera) else { return false }

        let devID = deviceIdentifier(for: camera)
        if camerasByID[devID] === camera {
            return false
        }

        camera.delegate = self
        camerasByID[devID] = camera
        lockedStateByDeviceID[devID] = camera.isAccessRestrictedAppleDevice
        catalogReadyDeviceIDs.remove(devID)

        if camera.hasOpenSession {
            if let files = camera.mediaFiles, !files.isEmpty {
                ingestCameraItems(files, for: camera)
                loadingCatalogDeviceIDs.remove(devID)
                onCatalogLoadingChanged?(devID, false)
            } else {
                loadingCatalogDeviceIDs.insert(devID)
                onCatalogLoadingChanged?(devID, true)
            }
        } else {
            loadingCatalogDeviceIDs.insert(devID)
            onCatalogLoadingChanged?(devID, true)
            camera.requestOpenSession()
        }

        if notifyImmediately {
            notifyDevicesChanged()
        }
        return true
    }

    private func classifyICFile(_ file: ICCameraFile, filename: String) -> SharedMediaKind? {
        if let utiString = file.uti, let utType = UTType(utiString) {
            if utType.conforms(to: .movie) || utType.conforms(to: .video) {
                return .video
            }
            if utType.conforms(to: .image) {
                return .photo
            }
        }
        return SafeFileTransfer.classifyMediaKind(filename: filename)
    }
}

extension IPhoneDeviceManager: ICDeviceBrowserDelegate {
    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let camera = device as? ICCameraDevice else { return }
            self.registerCamera(camera, notifyImmediately: !moreComing)
        }
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let devID = self.deviceIdentifier(for: device)
            self.cancelPendingIngest(forDeviceID: devID)
            self.camerasByID.removeValue(forKey: devID)
            self.cameraFilesByID.removeValue(forKey: devID)
            self.mediaByDeviceID.removeValue(forKey: devID)
            self.lockedStateByDeviceID.removeValue(forKey: devID)
            self.pendingReopenDeviceIDs.remove(devID)
            self.catalogReadyDeviceIDs.remove(devID)
            self.loadingCatalogDeviceIDs.remove(devID)
            self.onCatalogLoadingChanged?(devID, false)
            self.failPendingDownloads(forDeviceID: devID, error: IPhoneTransferError.deviceNotConnected)
            if !moreGoing {
                self.notifyDevicesChanged()
            }
        }
    }
}

extension IPhoneDeviceManager: ICCameraDeviceDelegate {
    func didRemove(_ device: ICDevice) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let devID = self.deviceIdentifier(for: device)
            self.cancelPendingIngest(forDeviceID: devID)
            self.camerasByID.removeValue(forKey: devID)
            self.cameraFilesByID.removeValue(forKey: devID)
            self.mediaByDeviceID.removeValue(forKey: devID)
            self.lockedStateByDeviceID.removeValue(forKey: devID)
            self.pendingReopenDeviceIDs.remove(devID)
            self.catalogReadyDeviceIDs.remove(devID)
            self.loadingCatalogDeviceIDs.remove(devID)
            self.onCatalogLoadingChanged?(devID, false)
            self.failPendingDownloads(forDeviceID: devID, error: IPhoneTransferError.deviceNotConnected)
            self.notifyDevicesChanged()
        }
    }

    func device(_ device: ICDevice, didOpenSessionWithError error: (any Error)?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let camera = device as? ICCameraDevice else { return }
            let devID = self.deviceIdentifier(for: camera)
            self.lockedStateByDeviceID[devID] = camera.isAccessRestrictedAppleDevice
            if let error {
                self.loadingCatalogDeviceIDs.remove(devID)
                self.onCatalogLoadingChanged?(devID, false)
                // Don't show a scary session-error toast when the iPhone is simply passcode-locked
                // (the dedicated Unlock/Trust pill & empty state already guide the user).
                if !camera.isAccessRestrictedAppleDevice {
                    self.onSessionError?("Could not open iPhone USB session: \(error.localizedDescription)")
                }
            } else {
                self.onSessionError?(nil)
                if let files = camera.mediaFiles, !files.isEmpty {
                    self.ingestCameraItems(files, for: camera)
                }
            }
            self.notifyDevicesChanged()
        }
    }

    func device(_ device: ICDevice, didCloseSessionWithError error: (any Error)?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let devID = self.deviceIdentifier(for: device)
            self.failPendingDownloads(
                forDeviceID: devID,
                error: error.map { IPhoneTransferError.downloadFailed($0.localizedDescription) } ?? IPhoneTransferError.deviceNotConnected
            )
            if self.pendingReopenDeviceIDs.remove(devID) != nil, let camera = self.camerasByID[devID] {
                camera.requestOpenSession()
            } else {
                self.loadingCatalogDeviceIDs.remove(devID)
                self.onCatalogLoadingChanged?(devID, false)
            }
            self.notifyDevicesChanged()
        }
    }

    func deviceDidBecomeReady(_ device: ICDevice) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let camera = device as? ICCameraDevice else { return }
            let devID = self.deviceIdentifier(for: camera)
            self.lockedStateByDeviceID[devID] = camera.isAccessRestrictedAppleDevice
            if let files = camera.mediaFiles, !files.isEmpty {
                self.ingestCameraItems(files, for: camera)
            }
            self.notifyDevicesChanged()
        }
    }

    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let devID = self.deviceIdentifier(for: device)
            self.cancelPendingIngest(forDeviceID: devID)
            self.lockedStateByDeviceID[devID] = device.isAccessRestrictedAppleDevice
            self.catalogReadyDeviceIDs.insert(devID)
            self.loadingCatalogDeviceIDs.remove(devID)
            if let files = device.mediaFiles {
                self.ingestCameraItems(files, for: device)
            }
            self.onCatalogLoadingChanged?(devID, false)
            self.notifyDevicesChanged()
        }
    }

    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        DispatchQueue.main.async { [weak self] in
            self?.enqueueCameraItems(items, for: camera)
        }
    }

    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let devID = self.deviceIdentifier(for: camera)
            self.cancelPendingIngest(forDeviceID: devID)
            guard let files = camera.mediaFiles else { return }
            self.cameraFilesByID[devID] = [:]
            self.mediaByDeviceID[devID] = []
            self.ingestCameraItems(files, for: camera)
        }
    }

    func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: (any Error)?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let file = item as? ICCameraFile else { return }
            let devID = self.deviceIdentifier(for: camera)
            guard let entry = self.cameraFilesByID[devID]?.first(where: { $0.value === file }) else { return }
            if let cgImage = thumbnail {
                let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                self.onThumbnailReceived?(entry.key, nsImage)
            } else {
                self.onThumbnailFailed?(entry.key)
            }
        }
    }

    func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: (any Error)?) {}
    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}

    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let devID = self.deviceIdentifier(for: device)
            self.lockedStateByDeviceID[devID] = false
            self.onSessionError?(nil)
            if let camera = device as? ICCameraDevice {
                if let files = camera.mediaFiles, !files.isEmpty {
                    self.ingestCameraItems(files, for: camera)
                } else if self.catalogReadyDeviceIDs.contains(devID) {
                    // If initial enumeration finished with 0 items while locked, reopen session cleanly now that it's unlocked
                    self.refreshDevice(id: devID)
                }
            }
            self.notifyDevicesChanged()
        }
    }

    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let devID = self.deviceIdentifier(for: device)
            self.lockedStateByDeviceID[devID] = true
            self.notifyDevicesChanged()
        }
    }
}

extension IPhoneDeviceManager: ICCameraDeviceDownloadDelegate {
    @objc func didDownloadFile(
        _ file: ICCameraFile,
        error: (any Error)?,
        options: [String: Any],
        contextInfo: UnsafeMutableRawPointer?
    ) {
        let savedFilename = options[ICDownloadOption.savedFilename.rawValue] as? String
        if Thread.isMainThread {
            completeDownloadOnMain(file: file, error: error, savedFilename: savedFilename)
        } else {
            DispatchQueue.main.async {
                self.completeDownloadOnMain(file: file, error: error, savedFilename: savedFilename)
            }
        }
    }

    private func completeDownloadOnMain(file: ICCameraFile, error: (any Error)?, savedFilename: String?) {
        guard let current = activeDownload, current.file === file else { return }
        activeDownload = nil
        defer { startNextDownloadOnMain() }

        if let error = error {
            current.continuation.resume(throwing: IPhoneTransferError.downloadFailed(error.localizedDescription))
            return
        }

        if let savedFilename {
            let candidate = current.stagingDir.appendingPathComponent(savedFilename)
            if FileManager.default.fileExists(atPath: candidate.path) {
                current.continuation.resume(returning: candidate)
                return
            }
        }

        if let files = try? FileManager.default.contentsOfDirectory(at: current.stagingDir, includingPropertiesForKeys: nil),
           let first = files.first {
            current.continuation.resume(returning: first)
            return
        }

        current.continuation.resume(throwing: IPhoneTransferError.downloadFailed("Downloaded file not found in staging folder."))
    }
}
