import FileProvider
import Foundation
import IOKit
import IOKit.usb
import ImageCaptureCore
import UniformTypeIdentifiers

struct StandaloneIPhoneEntry {
    let rawFilename: String
    let safeFilename: String
    let kind: SharedMediaKind
    let fileSize: Int64
    let creationDate: Date
}

enum StandaloneIPhoneStatus {
    case disconnected
    case locked
    case loading
    case ready(count: Int, latestDate: Date?, wasTruncated: Bool, totalOnDevice: Int)
    case empty(iCloudPhotosEnabled: Bool)
    case error(String)
}

/// Memory-bounded standalone `ImageCaptureCore` client for `CordedFileProvider.appex`.
/// Allows browsing and copying iPhone photos/videos in Finder even when `Corded.app` is quit,
/// while protecting Finder and macOS from memory spikes on 50K+ photo libraries via:
/// 1. Read-only IOKit USB gating (`VID 0x05AC` mobile PIDs) so `ICDeviceBrowser` never runs for Android.
/// 2. Hard catalog cap (`maxStandaloneIPhoneItems`, keeping newest items) + zero thumbnail caching.
/// 3. Kernel memory-pressure source (`.warning` / `.critical`) that immediately frees the catalog.
/// 4. Automatic 45-second idle session teardown and instant yield when `Corded.app` launches.
final class FileProviderIPhoneClient: NSObject {
    static let shared = FileProviderIPhoneClient()

    private let stateLock = NSLock()
    private var browser: ICDeviceBrowser?
    private var isBrowsing = false
    private var activeCamera: ICCameraDevice?
    private var activeDeviceID: String?
    private var pendingReopen = false
    private var isLocked = false
    private var isICloudPhotosEnabled = false
    private var catalogReady = false
    private var lastSessionError: String?

    /// Bounded in-memory catalog (capped at `SharedConstants.FinderCachePolicy.maxStandaloneIPhoneItems`).
    private var entries: [StandaloneIPhoneEntry] = []
    private var entriesBySafeName: [String: StandaloneIPhoneEntry] = [:]
    private var filesBySafeName: [String: ICCameraFile] = [:]
    private var wasTruncated = false
    private var totalDeviceCount = 0
    private var latestItemDate: Date?

    /// Waiters blocked in `ensureReady(timeout:)` during a cold start.
    private var readyWaiters: [DispatchSemaphore] = []

    /// Serialized download queue on main thread.
    private struct PendingDownload {
        let safeFilename: String
        let camera: ICCameraDevice
        let file: ICCameraFile
        let stagingDir: URL
        let progress: Progress
        let completion: (Result<URL, Error>) -> Void
    }

    private var activeDownload: PendingDownload?
    private var queuedDownloads: [PendingDownload] = []
    private var activeDownloadMonitor: DispatchSourceTimer?
    private let downloadMonitorLock = NSLock()
    private var downloadMonitorFinished = false

    /// Idle teardown & kernel memory-pressure monitor.
    private let lifecycleQueue = DispatchQueue(label: "com.corded.fileprovider.iphone-lifecycle", qos: .utility)
    private var idleTeardownWorkItem: DispatchWorkItem?
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    private override init() {
        super.init()
        installMemoryPressureMonitor()
    }

    // MARK: - Zero-I/O IOKit Apple Mobile USB Presence Check

    /// Checks macOS IORegistry (read-only, zero USB I/O, zero `libusb`) for a connected iPhone/iPad
    /// (`idVendor == 0x05AC`, mobile PID range `0x1280...0x12CF`).
    func hasAppleMobileUSBDevice() -> Bool {
        guard let matching = IOServiceMatching(kIOUSBDeviceClassName) else { return false }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return false
        }
        defer { IOObjectRelease(iterator) }

        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            let vid = Self.ioRegistryIntProperty(service, key: "idVendor")
            guard vid == 0x05AC else { continue }
            let pid = Self.ioRegistryIntProperty(service, key: "idProduct")
            if pid >= 0x1280 && pid <= 0x12CF {
                return true
            }
        }
        return false
    }

    private static func ioRegistryIntProperty(_ service: io_registry_entry_t, key: String) -> Int {
        guard let ref = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0) else {
            return -1
        }
        return (ref.takeRetainedValue() as? NSNumber)?.intValue ?? -1
    }

    // MARK: - Lifecycle, Yield & Memory Pressure Protection

    private func installMemoryPressureMonitor() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: lifecycleQueue
        )
        source.setEventHandler { [weak self] in
            self?.releaseMemoryUnderPressure()
        }
        source.resume()
        memoryPressureSource = source
    }

    private func releaseMemoryUnderPressure() {
        FileProviderEnumerator.clearMemoryCaches()
        SharedCatalogStore.clearMemoryCache()
        FileProviderADBClient.shared.clearMemoryCache()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // If no download is actively streaming, tear down session & release all ICCameraFile refs immediately.
            // If a download IS active, drop all other cached entries so RAM drops to near-zero while it finishes.
            if self.activeDownload == nil && self.queuedDownloads.isEmpty {
                self.closeSessionAndClearCatalogOnMain()
            } else {
                let keepName = self.activeDownload?.safeFilename
                self.stateLock.withLock {
                    if let keepName,
                       let keepEntry = self.entriesBySafeName[keepName],
                       let keepFile = self.filesBySafeName[keepName] {
                        self.entries = [keepEntry]
                        self.entriesBySafeName = [keepName: keepEntry]
                        self.filesBySafeName = [keepName: keepFile]
                    } else {
                        self.entries.removeAll(keepingCapacity: false)
                        self.entriesBySafeName.removeAll(keepingCapacity: false)
                        self.filesBySafeName.removeAll(keepingCapacity: false)
                    }
                    self.catalogReady = false
                }
            }
        }
    }

    /// Immediately releases the standalone iPhone session and catalog when `Corded.app` is active
    /// or when the user disables standalone iPhone Finder browsing.
    func yieldToHostApp() {
        let needsRelease = stateLock.withLock {
            isBrowsing || activeCamera != nil || !entries.isEmpty || catalogReady || !readyWaiters.isEmpty
        }
        guard needsRelease else { return }
        DispatchQueue.main.async { [weak self] in
            self?.closeSessionAndClearCatalogOnMain()
        }
    }

    private func bumpIdleTeardownTimer() {
        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            self.idleTeardownWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                DispatchQueue.main.async {
                    guard let self else { return }
                    guard self.activeDownload == nil && self.queuedDownloads.isEmpty else {
                        self.bumpIdleTeardownTimer()
                        return
                    }
                    self.closeSessionAndClearCatalogOnMain()
                }
            }
            self.idleTeardownWorkItem = work
            self.lifecycleQueue.asyncAfter(
                deadline: .now() + SharedConstants.FinderCachePolicy.standaloneIPhoneIdleSeconds,
                execute: work
            )
        }
    }

    private func closeSessionAndClearCatalogOnMain() {
        pendingReopen = false
        stopDownloadProgressMonitor()
        if let cam = activeCamera, activeDownload != nil {
            cam.cancelDownload()
        }
        failAllDownloadsOnMain(error: CocoaError(.userCancelled))

        if let cam = activeCamera {
            cam.requestCloseSession()
        }
        if isBrowsing, let b = browser {
            b.stop()
        }
        stateLock.withLock {
            isBrowsing = false
            activeCamera = nil
            activeDeviceID = nil
            isLocked = false
            isICloudPhotosEnabled = false
            catalogReady = false
            lastSessionError = nil
            entries.removeAll(keepingCapacity: false)
            entriesBySafeName.removeAll(keepingCapacity: false)
            filesBySafeName.removeAll(keepingCapacity: false)
            wasTruncated = false
            totalDeviceCount = 0
            latestItemDate = nil
            signalAllReadyWaitersLocked()
        }
    }

    private func signalFinderDomainRefresh() {
        let domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(SharedConstants.fileProviderDomainIdentifier),
            displayName: SharedConstants.fileProviderDomainDisplayName
        )
        if let manager = NSFileProviderManager(for: domain) {
            manager.signalEnumerator(for: .rootContainer) { _ in }
            manager.signalEnumerator(for: .workingSet) { _ in }
        }
    }

    // MARK: - Cold-Start Ensure Ready & Catalog Queries

    /// Ensures the standalone iPhone session is enumerated and ready (instant when warm, waits up to
    /// `timeout` seconds on a cold start). Must be called from a background queue (never main thread).
    func ensureReady(timeout: TimeInterval = 7.0) -> StandaloneIPhoneStatus {
        guard !SharedConstants.isHostAppActiveMarkerPresent else {
            yieldToHostApp()
            return .disconnected
        }
        guard hasAppleMobileUSBDevice() else {
            yieldToHostApp()
            return .disconnected
        }

        bumpIdleTeardownTimer()

        if let warm = currentStatusIfReady() {
            return warm
        }

        let waiter = DispatchSemaphore(value: 0)
        stateLock.withLock {
            readyWaiters.append(waiter)
        }

        DispatchQueue.main.async { [weak self] in
            self?.ensureBrowserAndSessionOnMain()
        }

        _ = waiter.wait(timeout: .now() + timeout)

        stateLock.withLock {
            readyWaiters.removeAll { $0 === waiter }
        }

        return currentStatusSnapshot()
    }

    func currentDeviceSignature() -> String {
        stateLock.withLock {
            if let id = activeDeviceID {
                return "iphone:\(id):locked=\(isLocked):n=\(entries.count)"
            }
            return "iphone:none"
        }
    }

    func cachedEntries() -> [StandaloneIPhoneEntry] {
        bumpIdleTeardownTimer()
        return stateLock.withLock { entries }
    }

    func cachedEntry(safeFilename: String) -> StandaloneIPhoneEntry? {
        bumpIdleTeardownTimer()
        return stateLock.withLock { entriesBySafeName[safeFilename] }
    }

    func folderStats() -> (count: Int, latestDate: Date?, versionTag: String, wasTruncated: Bool, totalOnDevice: Int) {
        stateLock.withLock {
            let ts = Int(latestItemDate?.timeIntervalSince1970 ?? 0)
            return (entries.count, latestItemDate, "ic\(entries.count)-t\(ts)", wasTruncated, totalDeviceCount)
        }
    }

    private func currentStatusIfReady() -> StandaloneIPhoneStatus? {
        stateLock.withLock {
            if catalogReady {
                if entries.isEmpty {
                    return isLocked ? .locked : .empty(iCloudPhotosEnabled: isICloudPhotosEnabled)
                }
                return .ready(
                    count: entries.count,
                    latestDate: latestItemDate,
                    wasTruncated: wasTruncated,
                    totalOnDevice: totalDeviceCount
                )
            }
            if activeCamera != nil && isLocked {
                return .locked
            }
            return nil
        }
    }

    private func currentStatusSnapshot() -> StandaloneIPhoneStatus {
        stateLock.withLock {
            if !entries.isEmpty {
                return .ready(
                    count: entries.count,
                    latestDate: latestItemDate,
                    wasTruncated: wasTruncated,
                    totalOnDevice: totalDeviceCount
                )
            }
            if activeCamera != nil && isLocked {
                return .locked
            }
            if let err = lastSessionError {
                return .error(err)
            }
            if catalogReady {
                return .empty(iCloudPhotosEnabled: isICloudPhotosEnabled)
            }
            if activeCamera != nil {
                return .loading
            }
            return hasAppleMobileUSBDevice() ? .loading : .disconnected
        }
    }

    private func signalAllReadyWaitersLocked() {
        for sem in readyWaiters {
            sem.signal()
        }
        readyWaiters.removeAll()
    }

    private func ensureBrowserAndSessionOnMain() {
        if browser == nil {
            let b = ICDeviceBrowser()
            b.delegate = self
            let maskRaw = ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue
            b.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue: maskRaw) ?? .camera
            browser = b
        }
        if !stateLock.withLock({ isBrowsing }), let b = browser {
            stateLock.withLock { isBrowsing = true }
            b.start()
        }
        // Adopt any already-known Apple camera in `browser.devices`
        if activeCamera == nil, let devices = browser?.devices {
            for device in devices {
                if let camera = device as? ICCameraDevice, Self.isAppleMobileCamera(camera) {
                    adoptCameraOnMain(camera)
                    break
                }
            }
        } else if let cam = activeCamera, !cam.hasOpenSession {
            cam.requestOpenSession()
        } else if let cam = activeCamera, stateLock.withLock({ catalogReady }) {
            stateLock.withLock {
                if cam.isAccessRestrictedAppleDevice {
                    isLocked = true
                }
                signalAllReadyWaitersLocked()
            }
        }
    }

    private func adoptCameraOnMain(_ camera: ICCameraDevice) {
        if let prior = activeCamera, prior !== camera {
            prior.requestCloseSession()
        }
        let devID = Self.deviceIdentifier(for: camera)
        camera.delegate = self
        stateLock.withLock {
            activeCamera = camera
            activeDeviceID = devID
            isLocked = camera.isAccessRestrictedAppleDevice
            isICloudPhotosEnabled = camera.iCloudPhotosEnabled
            catalogReady = false
            lastSessionError = nil
            entries.removeAll(keepingCapacity: false)
            entriesBySafeName.removeAll(keepingCapacity: false)
            filesBySafeName.removeAll(keepingCapacity: false)
            wasTruncated = false
            totalDeviceCount = 0
            latestItemDate = nil
        }
        bumpIdleTeardownTimer()

        if camera.hasOpenSession {
            if let files = camera.mediaFiles, !files.isEmpty {
                rebuildBoundedCatalog(from: files)
                stateLock.withLock {
                    catalogReady = true
                    signalAllReadyWaitersLocked()
                }
            } else if camera.isAccessRestrictedAppleDevice {
                stateLock.withLock {
                    isLocked = true
                    signalAllReadyWaitersLocked()
                }
            }
        } else {
            camera.requestOpenSession()
        }
    }

    // MARK: - Memory-Bounded Catalog Builder (50K+ Library Safe)

    private func rebuildBoundedCatalog(from items: [ICCameraItem]) {
        let maxCap = SharedConstants.FinderCachePolicy.maxStandaloneIPhoneItems

        // Release previous catalog references first to reduce peak RAM on 50K+ libraries
        stateLock.withLock {
            entries.removeAll(keepingCapacity: false)
            entriesBySafeName.removeAll(keepingCapacity: false)
            filesBySafeName.removeAll(keepingCapacity: false)
        }

        // Collect lightweight metadata + ICCameraFile references, then sort newest-first BEFORE
        // deduplicating so iOS 9,999-counter wraparound (e.g., 100APPLE/IMG_0001 vs 150APPLE/IMG_0001)
        // always keeps the newest photo instead of silently dropping it.
        var rawCandidates: [(rawName: String, safeName: String, kind: SharedMediaKind, fileSize: Int64, date: Date, file: ICCameraFile)] = []
        rawCandidates.reserveCapacity(items.count)

        for item in items {
            guard let file = item as? ICCameraFile else { continue }
            let rawName = file.name ?? "IMG_\(file.hash).JPG"
            guard let kind = Self.classifyICFile(file, filename: rawName) else { continue }
            let safeName = SafeFileTransfer.sanitizeFilename(rawName)
            rawCandidates.append((
                rawName: rawName,
                safeName: safeName,
                kind: kind,
                fileSize: Int64(file.fileSize),
                date: file.creationDate ?? Date.distantPast,
                file: file
            ))
        }

        rawCandidates.sort { $0.date > $1.date }

        let totalFound = rawCandidates.count
        let truncated = totalFound > maxCap

        var newEntries: [StandaloneIPhoneEntry] = []
        var newByName: [String: StandaloneIPhoneEntry] = [:]
        var newFiles: [String: ICCameraFile] = [:]
        let capCount = min(totalFound, maxCap)
        newEntries.reserveCapacity(capCount)
        newByName.reserveCapacity(capCount)
        newFiles.reserveCapacity(capCount)

        var seenNames = Set<String>()
        seenNames.reserveCapacity(capCount)

        for cand in rawCandidates {
            if newEntries.count >= maxCap { break }
            var finalSafeName = cand.safeName
            if !seenNames.insert(finalSafeName).inserted {
                let ns = cand.safeName as NSString
                let stem = ns.deletingPathExtension
                let ext = ns.pathExtension
                var suffix = 2
                repeat {
                    finalSafeName = ext.isEmpty ? "\(stem)_\(suffix)" : "\(stem)_\(suffix).\(ext)"
                    suffix += 1
                } while !seenNames.insert(finalSafeName).inserted
            }

            let entry = StandaloneIPhoneEntry(
                rawFilename: cand.rawName,
                safeFilename: finalSafeName,
                kind: cand.kind,
                fileSize: cand.fileSize,
                creationDate: cand.date
            )
            newEntries.append(entry)
            newByName[finalSafeName] = entry
            newFiles[finalSafeName] = cand.file
        }

        let newestDate = newEntries.first?.creationDate

        stateLock.withLock {
            entries = newEntries
            entriesBySafeName = newByName
            filesBySafeName = newFiles
            wasTruncated = truncated
            totalDeviceCount = totalFound
            latestItemDate = newestDate
        }
    }

    // MARK: - On-Demand Serialized File Download (Strict Read-Only)

    func downloadFile(
        safeFilename: String,
        progress: Progress,
        completion: @escaping (Result<URL, Error>) -> Void
    ) {
        bumpIdleTeardownTimer()

        if progress.isCancelled {
            completion(.failure(CocoaError(.userCancelled)))
            return
        }

        let (camera, file): (ICCameraDevice?, ICCameraFile?) = stateLock.withLock {
            (activeCamera, filesBySafeName[safeFilename])
        }

        guard let camera, let file else {
            completion(.failure(NSFileProviderError(.noSuchItem)))
            return
        }

        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("corded_fp_ic_\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        } catch {
            completion(.failure(error))
            return
        }

        let request = PendingDownload(
            safeFilename: safeFilename,
            camera: camera,
            file: file,
            stagingDir: stagingDir,
            progress: progress,
            completion: completion
        )

        progress.cancellationHandler = { [weak self] in
            DispatchQueue.main.async {
                self?.cancelQueuedDownloadOnMain(stagingDir: stagingDir)
            }
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else {
                try? FileManager.default.removeItem(at: stagingDir)
                completion(.failure(CocoaError(.userCancelled)))
                return
            }
            if progress.isCancelled {
                try? FileManager.default.removeItem(at: stagingDir)
                completion(.failure(CocoaError(.userCancelled)))
                return
            }
            self.queuedDownloads.append(request)
            if self.activeDownload == nil {
                self.startNextDownloadOnMain()
            }
        }
    }

    private func cancelQueuedDownloadOnMain(stagingDir: URL) {
        if let idx = queuedDownloads.firstIndex(where: { $0.stagingDir == stagingDir }) {
            let removed = queuedDownloads.remove(at: idx)
            try? FileManager.default.removeItem(at: removed.stagingDir)
            removed.progress.cancellationHandler = nil
            removed.completion(.failure(CocoaError(.userCancelled)))
        } else if let current = activeDownload, current.stagingDir == stagingDir {
            current.camera.cancelDownload()
        }
    }

    private func startNextDownloadOnMain() {
        guard activeDownload == nil else { return }
        while !queuedDownloads.isEmpty {
            let next = queuedDownloads.removeFirst()
            if next.progress.isCancelled {
                try? FileManager.default.removeItem(at: next.stagingDir)
                next.progress.cancellationHandler = nil
                next.completion(.failure(CocoaError(.userCancelled)))
                continue
            }
            guard activeCamera === next.camera else {
                try? FileManager.default.removeItem(at: next.stagingDir)
                next.progress.cancellationHandler = nil
                next.completion(.failure(NSFileProviderError(.serverUnreachable)))
                continue
            }

            activeDownload = next
            bumpIdleTeardownTimer()

            let expectedSize = max(Int64(next.file.fileSize), 1)
            next.progress.totalUnitCount = expectedSize
            startDownloadProgressMonitor(stagingDir: next.stagingDir, progress: next.progress, expectedSize: expectedSize)

            let options: [ICDownloadOption: Any] = [
                .downloadsDirectoryURL: next.stagingDir,
                .deleteAfterSuccessfulDownload: false,
                .overwrite: false
            ]
            next.camera.requestDownloadFile(
                next.file,
                options: options,
                downloadDelegate: self,
                didDownloadSelector: #selector(didDownloadFile(_:error:options:contextInfo:)),
                contextInfo: nil
            )
            return
        }
    }

    private func stopDownloadProgressMonitor() {
        downloadMonitorLock.withLock { downloadMonitorFinished = true }
        activeDownloadMonitor?.cancel()
        activeDownloadMonitor = nil
    }

    private func startDownloadProgressMonitor(stagingDir: URL, progress: Progress, expectedSize: Int64) {
        stopDownloadProgressMonitor()
        downloadMonitorLock.withLock { downloadMonitorFinished = false }
        let timer = DispatchSource.makeTimerSource(queue: lifecycleQueue)
        timer.schedule(deadline: .now() + 0.12, repeating: 0.15)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let isDone = self.downloadMonitorLock.withLock { self.downloadMonitorFinished }
            guard !isDone else { return }
            if let contents = try? FileManager.default.contentsOfDirectory(
                at: stagingDir,
                includingPropertiesForKeys: [.fileSizeKey]
            ), let first = contents.first,
               let size = try? first.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                self.downloadMonitorLock.withLock {
                    if !self.downloadMonitorFinished {
                        progress.completedUnitCount = min(Int64(size), expectedSize)
                    }
                }
            }
        }
        timer.resume()
        activeDownloadMonitor = timer
    }

    private func failAllDownloadsOnMain(error: Error) {
        stopDownloadProgressMonitor()
        activeDownloadMonitor = nil
        if let current = activeDownload {
            activeDownload = nil
            try? FileManager.default.removeItem(at: current.stagingDir)
            current.progress.cancellationHandler = nil
            current.completion(.failure(error))
        }
        let pending = queuedDownloads
        queuedDownloads.removeAll()
        for req in pending {
            try? FileManager.default.removeItem(at: req.stagingDir)
            req.progress.cancellationHandler = nil
            req.completion(.failure(error))
        }
    }

    // MARK: - Helpers

    private static func isAppleMobileCamera(_ camera: ICCameraDevice) -> Bool {
        let productKind = (camera.productKind ?? "").lowercased()
        let name = (camera.name ?? "").lowercased()
        return camera.usbVendorID == 0x05AC ||
            productKind.contains("iphone") ||
            productKind.contains("ipad") ||
            name.contains("iphone") ||
            name.contains("ipad")
    }

    private static func deviceIdentifier(for device: ICDevice) -> String {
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

    private static func classifyICFile(_ file: ICCameraFile, filename: String) -> SharedMediaKind? {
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

extension FileProviderIPhoneClient: ICDeviceBrowserDelegate {
    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let camera = device as? ICCameraDevice,
                  Self.isAppleMobileCamera(camera) else { return }
            guard !SharedConstants.isHostAppActiveMarkerPresent,
                  FinderSettingsStore.load().standaloneIPhoneFinderEnabled else { return }
            self.adoptCameraOnMain(camera)
        }
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let cam = self.activeCamera, cam === device else { return }
            self.closeSessionAndClearCatalogOnMain()
            self.signalFinderDomainRefresh()
        }
    }
}

extension FileProviderIPhoneClient: ICCameraDeviceDelegate {
    func didRemove(_ device: ICDevice) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let cam = self.activeCamera, cam === device else { return }
            self.closeSessionAndClearCatalogOnMain()
            self.signalFinderDomainRefresh()
        }
    }

    func device(_ device: ICDevice, didOpenSessionWithError error: (any Error)?) {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let camera = device as? ICCameraDevice,
                  self.activeCamera === camera else { return }
            self.stateLock.withLock {
                self.isLocked = camera.isAccessRestrictedAppleDevice
                self.isICloudPhotosEnabled = camera.iCloudPhotosEnabled
                if let error {
                    if !camera.isAccessRestrictedAppleDevice {
                        self.lastSessionError = error.localizedDescription
                    }
                    self.signalAllReadyWaitersLocked()
                } else {
                    self.lastSessionError = nil
                    if camera.isAccessRestrictedAppleDevice {
                        self.signalAllReadyWaitersLocked()
                    }
                }
            }
        }
    }

    func device(_ device: ICDevice, didCloseSessionWithError error: (any Error)?) {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let camera = device as? ICCameraDevice,
                  self.activeCamera === camera else { return }
            self.failAllDownloadsOnMain(error: error ?? NSFileProviderError(.serverUnreachable))
            if self.pendingReopen {
                self.pendingReopen = false
                camera.requestOpenSession()
            }
        }
    }

    func deviceDidBecomeReady(_ device: ICDevice) {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let camera = device as? ICCameraDevice,
                  self.activeCamera === camera else { return }
            self.stateLock.withLock {
                self.isLocked = camera.isAccessRestrictedAppleDevice
                self.isICloudPhotosEnabled = camera.iCloudPhotosEnabled
                if camera.isAccessRestrictedAppleDevice {
                    self.signalAllReadyWaitersLocked()
                }
            }
        }
    }

    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.activeCamera === device else { return }
            if let files = device.mediaFiles {
                self.rebuildBoundedCatalog(from: files)
            }
            self.stateLock.withLock {
                self.isLocked = device.isAccessRestrictedAppleDevice
                self.isICloudPhotosEnabled = device.iCloudPhotosEnabled
                self.lastSessionError = nil
                self.catalogReady = true
                self.signalAllReadyWaitersLocked()
            }
            self.signalFinderDomainRefresh()
        }
    }

    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.activeCamera === camera, let files = camera.mediaFiles else { return }
            self.rebuildBoundedCatalog(from: files)
        }
    }
    func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: (any Error)?) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: (any Error)?) {}
    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}

    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let camera = device as? ICCameraDevice,
                  self.activeCamera === camera else { return }
            self.stateLock.withLock {
                self.isLocked = false
                self.lastSessionError = nil
            }
            if let files = camera.mediaFiles, !files.isEmpty {
                self.rebuildBoundedCatalog(from: files)
                self.stateLock.withLock {
                    self.catalogReady = true
                    self.signalAllReadyWaitersLocked()
                }
            } else {
                // Initial enumeration finished with 0 items while locked — close & reopen session
                // cleanly so ImageCaptureCore populates the newly unlocked media catalog.
                self.stateLock.withLock {
                    self.catalogReady = false
                }
                if camera.hasOpenSession {
                    self.pendingReopen = true
                    camera.requestCloseSession()
                } else {
                    camera.requestOpenSession()
                }
            }
            self.signalFinderDomainRefresh()
        }
    }

    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let camera = device as? ICCameraDevice,
                  self.activeCamera === camera else { return }
            self.stateLock.withLock {
                self.isLocked = true
                self.signalAllReadyWaitersLocked()
            }
            self.signalFinderDomainRefresh()
        }
    }
}

extension FileProviderIPhoneClient: ICCameraDeviceDownloadDelegate {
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
        stopDownloadProgressMonitor()
        activeDownload = nil
        defer {
            bumpIdleTeardownTimer()
            startNextDownloadOnMain()
        }

        current.progress.cancellationHandler = nil

        if current.progress.isCancelled {
            try? FileManager.default.removeItem(at: current.stagingDir)
            current.completion(.failure(CocoaError(.userCancelled)))
            return
        }

        if let error {
            try? FileManager.default.removeItem(at: current.stagingDir)
            current.completion(.failure(error))
            return
        }

        var downloadedURL: URL?
        if let savedFilename {
            let candidate = current.stagingDir.appendingPathComponent(savedFilename)
            if FileManager.default.fileExists(atPath: candidate.path) {
                downloadedURL = candidate
            }
        }
        if downloadedURL == nil,
           let files = try? FileManager.default.contentsOfDirectory(at: current.stagingDir, includingPropertiesForKeys: nil),
           let first = files.first {
            downloadedURL = first
        }

        guard let sourceURL = downloadedURL else {
            try? FileManager.default.removeItem(at: current.stagingDir)
            current.completion(.failure(NSError(
                domain: NSFileProviderErrorDomain,
                code: NSFileProviderError.cannotSynchronize.rawValue,
                userInfo: [NSLocalizedDescriptionKey: "Downloaded iPhone file not found in temporary staging folder."]
            )))
            return
        }

        let finalURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("corded_fp_ic_\(UUID().uuidString)_\(current.safeFilename)", isDirectory: false)
        do {
            try FileManager.default.moveItem(at: sourceURL, to: finalURL)
            try? FileManager.default.removeItem(at: current.stagingDir)
            // Touch temp file mtime to "now" so stale-temp cleanup never removes old EXIF-dated photos
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: finalURL.path)
            current.progress.completedUnitCount = current.progress.totalUnitCount
            current.completion(.success(finalURL))
        } catch {
            try? FileManager.default.removeItem(at: current.stagingDir)
            try? FileManager.default.removeItem(at: finalURL)
            current.completion(.failure(error))
        }
    }
}
