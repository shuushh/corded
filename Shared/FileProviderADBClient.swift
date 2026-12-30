import Darwin
import Foundation

struct ADBRemoteEntry: Codable, Hashable {
    let serial: String
    let remotePath: String
    let name: String
    let isDirectory: Bool
    let fileSize: Int64
    let modificationDate: Date
}

enum ADBStatusSummary: Equatable {
    case authorized(serial: String, model: String)
    case unauthorized(serial: String)
    case disconnected
}

/// Lightweight, strictly offline, zero-shell-injection ADB client shared by the Finder File Provider extension.
/// Executes the bundled `adb` binary over a private App Group UNIX domain socket (`localfilesystem:...`).
final class FileProviderADBClient {
    static let shared = FileProviderADBClient()

    private struct CachedMetadataEntry {
        let entry: ADBRemoteEntry
        let cachedAt: Date
    }

    private let metadataLock = NSLock()
    private var metadataCache: [String: CachedMetadataEntry] = [:]
    private static let maxMetadataCacheEntries = 10_000
    private static let metadataCacheTTL: TimeInterval = 120.0
    private let idleLock = NSLock()
    private var activePullCount: Int = 0
    private var idleShutdownWork: DispatchWorkItem?
    private var hostWatchTimer: DispatchSourceTimer?
    private let detectLock = NSLock()
    private let yieldLock = NSLock()

    private var adbExecutableURL: URL? {
        // 1. Extension's own bundled Resources/adb (preferred inside App Sandbox)
        if let own = Bundle.main.url(forResource: "adb", withExtension: nil),
           FileManager.default.isExecutableFile(atPath: own.path) {
            return own
        }
        // 2. Host app's Contents/Resources/adb (Contents/PlugIns/*.appex -> Contents/Resources/adb)
        let hostResourcesADB = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/adb", isDirectory: false)
        if FileManager.default.isExecutableFile(atPath: hostResourcesADB.path) {
            return hostResourcesADB
        }
        return nil
    }

    private var adbSocketArgument: String {
        "localfilesystem:\(SharedConstants.localADBSocketPath(suffix: "fp-adb"))"
    }

    private func offlineEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["ADB_MDNS"] = "0"
        env["ADB_MDNS_OPENSCREEN"] = "0"
        env["ADB_MDNS_AUTO_CONNECT"] = ""
        if let adbHome = SharedConstants.sharedADBHomeURL {
            env["ANDROID_USER_HOME"] = adbHome.path
        }
        return env
    }

    // MARK: - Device Detection & USB Ownership Yielding

    /// Stops the File Provider's own local `adb` daemon immediately so `Corded.app` gets exclusive
    /// uncontested USB ADB access whenever the main app launches.
    func yieldUSBToHostApp() {
        yieldLock.withLock {
            idleLock.withLock {
                idleShutdownWork?.cancel()
                idleShutdownWork = nil
                hostWatchTimer?.cancel()
                hostWatchTimer = nil
            }
            clearMemoryCache()
            let sockPath = SharedConstants.localADBSocketPath(suffix: "fp-adb")
            if FileManager.default.fileExists(atPath: sockPath) {
                _ = try? runADB(arguments: ["kill-server"], timeout: 2.0, scheduleIdleShutdown: false)
                try? FileManager.default.removeItem(atPath: sockPath)
            }
            SharedConstants.setFPADBActiveMarker(false)
        }
    }

    func clearMemoryCache() {
        metadataLock.withLock {
            metadataCache.removeAll(keepingCapacity: false)
        }
    }

    private func bumpIdleShutdownTimer() {
        SharedConstants.setFPADBActiveMarker(true)
        idleLock.withLock {
            idleShutdownWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let hasActivePulls = self.idleLock.withLock { self.activePullCount > 0 }
                if hasActivePulls {
                    self.bumpIdleShutdownTimer()
                    return
                }
                self.yieldUSBToHostApp()
            }
            idleShutdownWork = work
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 45.0, execute: work)

            // Watch `host_active.marker` every 0.4s while `fp-adb` is running so the moment
            // `Corded.app` launches we release USB immediately without waiting for `fileproviderd`.
            if hostWatchTimer == nil {
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                timer.schedule(deadline: .now() + 0.4, repeating: 0.4)
                timer.setEventHandler { [weak self] in
                    if SharedConstants.isHostAppActiveMarkerPresent {
                        self?.yieldUSBToHostApp()
                    }
                }
                hostWatchTimer = timer
                timer.resume()
            }
        }
    }

    func detectStatus() -> ADBStatusSummary {
        if SharedConstants.isHostAppActiveMarkerPresent {
            yieldUSBToHostApp()
            return .disconnected
        }

        // Serialize cold-start daemon probes so concurrent Finder requests wait cleanly for USB handshake
        return detectLock.withLock {
            if SharedConstants.isHostAppActiveMarkerPresent {
                yieldUSBToHostApp()
                return .disconnected
            }

            let sockPath = SharedConstants.localADBSocketPath(suffix: "fp-adb")
            let daemonWasCold = !FileManager.default.fileExists(atPath: sockPath)

            guard var result = try? runADBWithStderr(arguments: ["devices", "-l"], timeout: 5.0) else {
                return .disconnected
            }

            var parsed = parseDevicesStatus(result.stdout)
            let daemonJustStarted = daemonWasCold ||
                result.stderr.contains("daemon started") ||
                result.stderr.contains("daemon not running")

            // After cold daemon startup, `adb` needs ~400–800ms to finish USB enumeration & RSA handshake.
            if parsed == .disconnected && daemonJustStarted {
                for _ in 0..<4 {
                    if SharedConstants.isHostAppActiveMarkerPresent {
                        yieldUSBToHostApp()
                        return .disconnected
                    }
                    Thread.sleep(forTimeInterval: 0.55)
                    guard let retry = try? runADBWithStderr(arguments: ["devices", "-l"], timeout: 4.0) else {
                        break
                    }
                    result = retry
                    parsed = parseDevicesStatus(result.stdout)
                    if parsed != .disconnected {
                        break
                    }
                }
            }

            return parsed
        }
    }

    private func parseDevicesStatus(_ output: String) -> ADBStatusSummary {
        var unauthorizedSerial: String?
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("List of devices") || line.hasPrefix("*") { continue }
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard tokens.count >= 2 else { continue }
            let serial = tokens[0]
            let state = tokens[1]

            if state == "device" {
                var model = "Android Phone"
                for token in tokens.dropFirst(2) where token.hasPrefix("model:") {
                    model = String(token.dropFirst("model:".count)).replacingOccurrences(of: "_", with: " ")
                }
                return .authorized(serial: serial, model: model)
            } else if state == "unauthorized" {
                unauthorizedSerial = serial
            }
        }

        if let unauth = unauthorizedSerial {
            return .unauthorized(serial: unauth)
        }
        return .disconnected
    }

    // MARK: - Directory Listing (On-Demand)

    /// Lists top-level user folders on `/sdcard` (prioritizing `DCIM`, `Pictures`, `Movies`, `Download`).
    func listRootFolders(serial: String) -> [ADBRemoteEntry] {
        let allEntries = listDirectory(serial: serial, remoteDirectory: "/sdcard")
        let directories = allEntries.filter { $0.isDirectory && !$0.name.hasPrefix(".") }

        let priorityNames = ["DCIM", "Pictures", "Movies", "Download", "Downloads", "Documents", "Music", "Recordings"]
        let filtered = directories.filter { dir in
            // Hide Android internal data folder from root Finder clutter
            dir.name.caseInsensitiveCompare("Android") != .orderedSame &&
            dir.name.caseInsensitiveCompare("Alarms") != .orderedSame &&
            dir.name.caseInsensitiveCompare("Notifications") != .orderedSame &&
            dir.name.caseInsensitiveCompare("Ringtones") != .orderedSame &&
            dir.name.caseInsensitiveCompare("Podcasts") != .orderedSame &&
            dir.name.caseInsensitiveCompare("Audiobooks") != .orderedSame
        }

        let source = filtered.isEmpty ? directories : filtered
        return source.sorted { a, b in
            let ia = priorityNames.firstIndex(where: { $0.caseInsensitiveCompare(a.name) == .orderedSame }) ?? 99
            let ib = priorityNames.firstIndex(where: { $0.caseInsensitiveCompare(b.name) == .orderedSame }) ?? 99
            if ia != ib { return ia < ib }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// Lists immediate children (subfolders and files) of a remote directory on the phone.
    /// Throws on invalid paths or ADB failures so callers never mistake a transient error for an empty folder.
    func listDirectoryThrowing(serial: String, remoteDirectory: String) throws -> [ADBRemoteEntry] {
        guard isValidSerial(serial), isValidRemotePath(remoteDirectory) else {
            throw SafeTransferError.pathTraversalDetected
        }
        // `ls -lnL` follows `/sdcard` symlink cleanly and outputs numeric size, date, and intact filenames
        let target = remoteDirectory.hasSuffix("/") ? remoteDirectory : remoteDirectory + "/"
        let quotedTarget = SafeFileTransfer.posixShellQuote(target)
        let output = try runADB(arguments: ["-s", serial, "shell", "ls", "-lnL", "--", quotedTarget], timeout: 10.0)

        let entries = parseLSOutput(output, parentDirectory: remoteDirectory, serial: serial)
        cacheEntries(entries)
        return entries
    }

    /// Lists immediate children (subfolders and files) of a remote directory on the phone.
    func listDirectory(serial: String, remoteDirectory: String) -> [ADBRemoteEntry] {
        (try? listDirectoryThrowing(serial: serial, remoteDirectory: remoteDirectory)) ?? []
    }

    /// Queries metadata for a single remote path if not currently cached (e.g. after extension restart).
    /// Never synthesizes a zero-byte fallback entry (which would bypass the 500 MB Finder download guard).
    func statEntry(serial: String, remotePath: String, expectedDirectory: Bool) -> ADBRemoteEntry? {
        if let cached = cachedEntry(serial: serial, remotePath: remotePath) {
            return cached
        }
        guard isValidSerial(serial), isValidRemotePath(remotePath) else { return nil }

        let parent = (remotePath as NSString).deletingLastPathComponent
        let targetName = (remotePath as NSString).lastPathComponent
        if parent.hasPrefix("/sdcard") || parent.hasPrefix("/storage") {
            let siblings = listDirectory(serial: serial, remoteDirectory: parent)
            if let match = siblings.first(where: { $0.name == targetName }) {
                return match
            }
        }

        // Direct single-entry stat via `ls -lnLd -- <quoted>` so real file sizes are always known
        let quotedPath = SafeFileTransfer.posixShellQuote(remotePath)
        guard let output = try? runADB(arguments: ["-s", serial, "shell", "ls", "-lnLd", "--", quotedPath], timeout: 6.0),
              let entry = parseSingleLSEntry(output, remotePath: remotePath, expectedDirectory: expectedDirectory, serial: serial) else {
            return nil
        }
        cacheEntries([entry])
        return entry
    }

    // MARK: - On-Demand Safe File Pull (Atomic .part + Progress + Cancellation)

    func pullFile(
        serial: String,
        remotePath: String,
        expectedSize: Int64,
        progress: Progress,
        completion: @escaping (Result<URL, Error>) -> Void
    ) {
        guard isValidSerial(serial), isValidRemotePath(remotePath) else {
            completion(.failure(SafeTransferError.pathTraversalDetected))
            return
        }
        guard let adbURL = adbExecutableURL else {
            completion(.failure(NSError(
                domain: "com.corded.fileprovider",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Bundled ADB binary not found inside Corded."]
            )))
            return
        }

        let rawName = (remotePath as NSString).lastPathComponent
        let safeName = SafeFileTransfer.sanitizeFilename(rawName)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("corded_fp_\(UUID().uuidString.prefix(8))", isDirectory: true)
        let partURL = tempDir.appendingPathComponent(".\(safeName).part", isDirectory: false)
        let finalURL = tempDir.appendingPathComponent(safeName, isDirectory: false)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.idleLock.withLock { self.activePullCount += 1 }
            self.bumpIdleShutdownTimer()
            defer {
                self.idleLock.withLock {
                    self.activePullCount = max(0, self.activePullCount - 1)
                }
                self.bumpIdleShutdownTimer()
            }

            do {
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            } catch {
                completion(.failure(error))
                return
            }

            let process = Process()
            process.executableURL = adbURL
            // Explicit argument array — ZERO shell invocation!
            process.arguments = ["-L", self.adbSocketArgument, "-s", serial, "pull", remotePath, partURL.path]
            process.environment = self.offlineEnvironment()

            let stderrPipe = Pipe()
            process.standardOutput = FileHandle.nullDevice
            process.standardError = stderrPipe

            progress.totalUnitCount = max(expectedSize, 1)
            progress.completedUnitCount = 0

            let cancelLock = NSLock()
            var didLaunch = false
            progress.cancellationHandler = {
                cancelLock.withLock {
                    if didLaunch && process.isRunning {
                        process.terminate()
                    }
                }
            }

            if cancelLock.withLock({ progress.isCancelled }) {
                try? FileManager.default.removeItem(at: tempDir)
                completion(.failure(CocoaError(.userCancelled)))
                return
            }

            // Stream byte progress from growing `.part` file into Finder's native Progress bar
            let monitorLock = NSLock()
            var monitorFinished = false
            let monitorTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            monitorTimer.schedule(deadline: .now() + 0.15, repeating: 0.15)
            monitorTimer.setEventHandler {
                let isDone = monitorLock.withLock { monitorFinished }
                guard !isDone else { return }
                if let attrs = try? FileManager.default.attributesOfItem(atPath: partURL.path),
                   let written = attrs[.size] as? NSNumber {
                    let bytes = min(written.int64Value, max(expectedSize, 1))
                    monitorLock.withLock {
                        if !monitorFinished {
                            progress.completedUnitCount = bytes
                        }
                    }
                }
            }
            monitorTimer.resume()

            func stopMonitor() {
                monitorLock.withLock { monitorFinished = true }
                monitorTimer.cancel()
            }

            do {
                try process.run()
                cancelLock.withLock {
                    didLaunch = true
                    if progress.isCancelled && process.isRunning {
                        process.terminate()
                    }
                }
                let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                try? stderrPipe.fileHandleForReading.close()
                process.waitUntilExit()
                stopMonitor()

                if progress.isCancelled || process.terminationReason == .uncaughtSignal {
                    try? FileManager.default.removeItem(at: tempDir)
                    completion(.failure(CocoaError(.userCancelled)))
                    return
                }

                guard process.terminationStatus == 0, FileManager.default.fileExists(atPath: partURL.path) else {
                    try? FileManager.default.removeItem(at: tempDir)
                    let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "ADB pull failed"
                    completion(.failure(NSError(
                        domain: "com.corded.fileprovider",
                        code: Int(process.terminationStatus),
                        userInfo: [NSLocalizedDescriptionKey: msg]
                    )))
                    return
                }

                // Atomic rename from `.part` to final temporary file handed to FileProvider
                try FileManager.default.moveItem(at: partURL, to: finalURL)
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: finalURL.path)
                progress.completedUnitCount = progress.totalUnitCount
                completion(.success(finalURL))
            } catch {
                stopMonitor()
                try? FileManager.default.removeItem(at: tempDir)
                completion(.failure(error))
            }
        }
    }

    // MARK: - Subprocess & Validation Helpers

    private func runADB(arguments: [String], timeout: TimeInterval, scheduleIdleShutdown: Bool = true) throws -> String {
        try runADBWithStderr(arguments: arguments, timeout: timeout, scheduleIdleShutdown: scheduleIdleShutdown).stdout
    }

    private func runADBWithStderr(
        arguments: [String],
        timeout: TimeInterval,
        scheduleIdleShutdown: Bool = true
    ) throws -> (stdout: String, stderr: String) {
        guard let adbURL = adbExecutableURL else {
            throw NSError(domain: "com.corded.fileprovider", code: -1, userInfo: nil)
        }

        let process = Process()
        process.executableURL = adbURL
        process.arguments = ["-L", adbSocketArgument] + arguments
        process.environment = offlineEnvironment()

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()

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

        if scheduleIdleShutdown {
            bumpIdleShutdownTimer()
        }

        guard process.terminationStatus == 0 else {
            throw NSError(domain: "com.corded.fileprovider", code: Int(process.terminationStatus), userInfo: nil)
        }
        return (
            String(data: outData, encoding: .utf8) ?? "",
            String(data: errData, encoding: .utf8) ?? ""
        )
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

    func isValidSerial(_ serial: String) -> Bool {
        guard !serial.isEmpty, serial.count <= 128 else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:-")
        return serial.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    func isValidRemotePath(_ path: String) -> Bool {
        guard path == "/sdcard" || path.hasPrefix("/sdcard/") || path.hasPrefix("/storage/") else {
            return false
        }
        let comps = path.split(separator: "/")
        guard !comps.contains(".."), !comps.contains(".") else { return false }
        return !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
    }

    // MARK: - Metadata Cache & `ls -lnL` Parser

    private func cacheKey(serial: String, remotePath: String) -> String {
        "\(serial)|\(remotePath)"
    }

    private func cacheEntries(_ entries: [ADBRemoteEntry]) {
        let now = Date()
        metadataLock.withLock {
            if metadataCache.count + entries.count > Self.maxMetadataCacheEntries {
                let cutoff = now.addingTimeInterval(-Self.metadataCacheTTL)
                metadataCache = metadataCache.filter { $0.value.cachedAt >= cutoff }
                if metadataCache.count + entries.count > Self.maxMetadataCacheEntries {
                    metadataCache.removeAll(keepingCapacity: false)
                }
            }
            for entry in entries {
                metadataCache[cacheKey(serial: entry.serial, remotePath: entry.remotePath)] =
                    CachedMetadataEntry(entry: entry, cachedAt: now)
            }
        }
    }

    private func cachedEntry(serial: String, remotePath: String) -> ADBRemoteEntry? {
        let now = Date()
        return metadataLock.withLock {
            let key = cacheKey(serial: serial, remotePath: remotePath)
            guard let item = metadataCache[key] else { return nil }
            if now.timeIntervalSince(item.cachedAt) > Self.metadataCacheTTL {
                metadataCache.removeValue(forKey: key)
                return nil
            }
            return item.entry
        }
    }

    private func parseLSLine(
        _ line: String,
        isoDF: DateFormatter,
        bsdYearDF: DateFormatter,
        bsdTimeDF: DateFormatter,
        currentYear: Int
    ) -> (isDir: Bool, size: Int64, date: Date, rawName: String)? {
        let isDir = line.hasPrefix("d")
        let isFile = line.hasPrefix("-")
        guard isDir || isFile else { return nil }

        let fields = splitLSFields(line, maxFields: 8)
        guard fields.count == 8 else { return nil }

        let size: Int64
        if isDir {
            size = 0
        } else {
            guard let parsed = Int64(fields[4]), parsed >= 0 else { return nil }
            size = parsed
        }

        if let iso = isoDF.date(from: "\(fields[5]) \(fields[6])") {
            return (isDir, size, iso, fields[7])
        }

        // BusyBox / older Android format: `MMM dd HH:mm name` or `MMM dd yyyy name` (9 fields)
        let bsdFields = splitLSFields(line, maxFields: 9)
        guard bsdFields.count == 9 else { return nil }
        let m = bsdFields[5]
        let d = bsdFields[6]
        let ty = bsdFields[7]
        let date: Date
        if ty.contains(":") {
            date = bsdTimeDF.date(from: "\(m) \(d) \(ty) \(currentYear)") ?? Date()
        } else {
            date = bsdYearDF.date(from: "\(m) \(d) \(ty)") ?? Date()
        }
        return (isDir, size, date, bsdFields[8])
    }

    private func makeLSDateFormatters() -> (iso: DateFormatter, bsdYear: DateFormatter, bsdTime: DateFormatter, year: Int) {
        let iso = DateFormatter()
        iso.locale = Locale(identifier: "en_US_POSIX")
        iso.dateFormat = "yyyy-MM-dd HH:mm"

        let bsdYear = DateFormatter()
        bsdYear.locale = Locale(identifier: "en_US_POSIX")
        bsdYear.dateFormat = "MMM dd yyyy"

        let bsdTime = DateFormatter()
        bsdTime.locale = Locale(identifier: "en_US_POSIX")
        bsdTime.dateFormat = "MMM dd HH:mm yyyy"

        return (iso, bsdYear, bsdTime, Calendar.current.component(.year, from: Date()))
    }

    private func parseSingleLSEntry(
        _ output: String,
        remotePath: String,
        expectedDirectory: Bool,
        serial: String
    ) -> ADBRemoteEntry? {
        let fmts = makeLSDateFormatters()
        let targetName = (remotePath as NSString).lastPathComponent
        guard !targetName.isEmpty else { return nil }

        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .newlines)
            if line.isEmpty { continue }
            guard let parsed = parseLSLine(line, isoDF: fmts.iso, bsdYearDF: fmts.bsdYear, bsdTimeDF: fmts.bsdTime, currentYear: fmts.year),
                  parsed.isDir == expectedDirectory else { continue }

            return ADBRemoteEntry(
                serial: serial,
                remotePath: remotePath,
                name: targetName,
                isDirectory: parsed.isDir,
                fileSize: parsed.size,
                modificationDate: parsed.date
            )
        }
        return nil
    }

    private func parseLSOutput(_ output: String, parentDirectory: String, serial: String) -> [ADBRemoteEntry] {
        var result: [ADBRemoteEntry] = []
        let baseDir = parentDirectory.hasSuffix("/") ? String(parentDirectory.dropLast()) : parentDirectory
        let fmts = makeLSDateFormatters()

        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .newlines)
            if line.isEmpty || line.hasPrefix("total ") { continue }

            guard let parsed = parseLSLine(line, isoDF: fmts.iso, bsdYearDF: fmts.bsdYear, bsdTimeDF: fmts.bsdTime, currentYear: fmts.year) else {
                continue
            }

            // Skip hidden dotfiles/folders (`.thumbnails`, `.trashed-*`, `.nomedia`)
            guard !parsed.rawName.isEmpty, !parsed.rawName.hasPrefix(".") else { continue }

            let fullPath = "\(baseDir)/\(parsed.rawName)"
            guard isValidRemotePath(fullPath) else { continue }

            result.append(ADBRemoteEntry(
                serial: serial,
                remotePath: fullPath,
                name: parsed.rawName,
                isDirectory: parsed.isDir,
                fileSize: parsed.size,
                modificationDate: parsed.date
            ))
        }

        // Folders first, then files by newest date
        return result.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory && !b.isDirectory }
            if a.isDirectory {
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            if a.modificationDate != b.modificationDate {
                return a.modificationDate > b.modificationDate
            }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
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

        // Advance past exactly one whitespace separator before the filename so leading spaces in filenames are preserved.
        if idx < end && (line[idx] == " " || line[idx] == "\t") {
            idx = line.index(after: idx)
        }
        if idx < end {
            result.append(String(line[idx..<end]))
        }
        return result
    }
}
