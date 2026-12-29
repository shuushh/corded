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
    private let browser = ICDeviceBrowser()
    private var camerasByID: [String: ICCameraDevice] = [:]
    private var cameraFilesByID: [String: [String: ICCameraFile]] = [:]
    private var mediaByDeviceID: [String: [MediaItem]] = [:]
    private var lockedStateByDeviceID: [String: Bool] = [:]

    var onDevicesChanged: (([ConnectedDevice]) -> Void)?
    var onMediaUpdated: ((String, [MediaItem]) -> Void)?
    var onThumbnailReceived: ((String, NSImage) -> Void)?

    private var activeDownloadContinuation: CheckedContinuation<URL, Error>?
    private var activeDownloadStagingDir: URL?
    private var isBrowsing = false

    override init() {
        super.init()
        browser.delegate = self
        let maskRaw = ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue
        browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue: maskRaw) ?? .camera
    }

    /// Starts `ICDeviceBrowser` ONLY when an Apple mobile USB device (VID 0x05AC) is connected.
    /// Keeping `ICDeviceBrowser` stopped when only Android devices are attached prevents macOS's
    /// `ptpcamerad` daemon from claiming exclusive USB access to Android MTP interfaces.
    func syncUSBPresence(hasAppleMobileDevice: Bool) {
        if hasAppleMobileDevice {
            if !isBrowsing {
                isBrowsing = true
                browser.start()
            }
        } else {
            if isBrowsing {
                stop()
            }
        }
    }

    func start() {
        if mtp_bridge_has_apple_mobile_usb_device() {
            syncUSBPresence(hasAppleMobileDevice: true)
        }
    }

    func stop() {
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
        notifyDevicesChanged()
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
                isLockedOrPasscodeRequired: lockedStateByDeviceID[id] ?? false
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
    func downloadItem(
        _ item: MediaItem,
        to destinationDirectory: URL,
        policy: DuplicateResolutionPolicy,
        progressHandler: @escaping (Int64, Int64) -> Void
    ) async throws -> (finalURL: URL, skippedAsDuplicate: Bool) {
        guard let camera = camerasByID[item.deviceID] else {
            throw IPhoneTransferError.deviceNotConnected
        }
        guard let file = cameraFilesByID[item.deviceID]?[item.id] else {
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
            progressHandler(item.fileSize, item.fileSize)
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
            downloadedTempURL = try await performICDownload(camera: camera, file: file, into: stagingDir)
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

    private func performICDownload(camera: ICCameraDevice, file: ICCameraFile, into stagingDir: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.main.async {
                self.activeDownloadContinuation = continuation
                self.activeDownloadStagingDir = stagingDir

                let options: [ICDownloadOption: Any] = [
                    .downloadsDirectoryURL: stagingDir,
                    .deleteAfterSuccessfulDownload: false,
                    .overwrite: false
                ]
                camera.requestDownloadFile(
                    file,
                    options: options,
                    downloadDelegate: self,
                    didDownloadSelector: #selector(self.didDownloadFile(_:error:options:contextInfo:)),
                    contextInfo: nil
                )
            }
        }
    }

    private func deviceIdentifier(for device: ICDevice) -> String {
        if let serial = device.serialNumberString, !serial.isEmpty {
            return "iphone-\(serial)"
        }
        if let uuid = device.uuidString, !uuid.isEmpty {
            return "iphone-\(uuid)"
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
        }

        existingList.sort { $0.creationDate > $1.creationDate }
        cameraFilesByID[devID] = fileMap
        mediaByDeviceID[devID] = existingList
        onMediaUpdated?(devID, existingList)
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
        guard let camera = device as? ICCameraDevice else { return }

        // Only handle Apple USB devices here (Android devices are managed by AndroidDeviceManager)
        let productKind = (camera.productKind ?? "").lowercased()
        let name = (camera.name ?? "").lowercased()
        let isAppleDevice = camera.usbVendorID == 0x05AC ||
            productKind.contains("iphone") ||
            productKind.contains("ipad") ||
            name.contains("iphone") ||
            name.contains("ipad")
        guard isAppleDevice else { return }

        let devID = deviceIdentifier(for: camera)
        camera.delegate = self
        camerasByID[devID] = camera
        lockedStateByDeviceID[devID] = camera.isAccessRestrictedAppleDevice
        camera.requestOpenSession()

        if !moreComing {
            notifyDevicesChanged()
        }
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        let devID = deviceIdentifier(for: device)
        camerasByID.removeValue(forKey: devID)
        cameraFilesByID.removeValue(forKey: devID)
        mediaByDeviceID.removeValue(forKey: devID)
        lockedStateByDeviceID.removeValue(forKey: devID)
        if !moreGoing {
            notifyDevicesChanged()
        }
    }
}

extension IPhoneDeviceManager: ICCameraDeviceDelegate {
    func didRemove(_ device: ICDevice) {
        let devID = deviceIdentifier(for: device)
        camerasByID.removeValue(forKey: devID)
        cameraFilesByID.removeValue(forKey: devID)
        mediaByDeviceID.removeValue(forKey: devID)
        lockedStateByDeviceID.removeValue(forKey: devID)
        notifyDevicesChanged()
    }

    func device(_ device: ICDevice, didOpenSessionWithError error: (any Error)?) {
        guard let camera = device as? ICCameraDevice else { return }
        let devID = deviceIdentifier(for: camera)
        lockedStateByDeviceID[devID] = camera.isAccessRestrictedAppleDevice
        if let files = camera.mediaFiles, !files.isEmpty {
            ingestCameraItems(files, for: camera)
        }
        notifyDevicesChanged()
    }

    func device(_ device: ICDevice, didCloseSessionWithError error: (any Error)?) {
        notifyDevicesChanged()
    }

    func deviceDidBecomeReady(_ device: ICDevice) {
        guard let camera = device as? ICCameraDevice else { return }
        let devID = deviceIdentifier(for: camera)
        lockedStateByDeviceID[devID] = false
        if let files = camera.mediaFiles, !files.isEmpty {
            ingestCameraItems(files, for: camera)
        }
        notifyDevicesChanged()
    }

    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        let devID = deviceIdentifier(for: device)
        lockedStateByDeviceID[devID] = false
        if let files = device.mediaFiles {
            ingestCameraItems(files, for: device)
        }
        notifyDevicesChanged()
    }

    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        ingestCameraItems(items, for: camera)
    }

    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {
        let devID = deviceIdentifier(for: camera)
        guard let files = camera.mediaFiles else { return }
        cameraFilesByID[devID] = [:]
        mediaByDeviceID[devID] = []
        ingestCameraItems(files, for: camera)
    }

    func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: (any Error)?) {
        guard let cgImage = thumbnail, let file = item as? ICCameraFile else { return }
        let devID = deviceIdentifier(for: camera)
        if let entry = cameraFilesByID[devID]?.first(where: { $0.value === file }) {
            let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            onThumbnailReceived?(entry.key, nsImage)
        }
    }

    func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: (any Error)?) {}
    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}

    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {
        let devID = deviceIdentifier(for: device)
        lockedStateByDeviceID[devID] = false
        notifyDevicesChanged()
    }

    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {
        let devID = deviceIdentifier(for: device)
        lockedStateByDeviceID[devID] = true
        notifyDevicesChanged()
    }
}

extension IPhoneDeviceManager: ICCameraDeviceDownloadDelegate {
    @objc func didDownloadFile(
        _ file: ICCameraFile,
        error: (any Error)?,
        options: [String: Any],
        contextInfo: UnsafeMutableRawPointer?
    ) {
        guard let continuation = activeDownloadContinuation else { return }
        let stagingDir = activeDownloadStagingDir
        activeDownloadContinuation = nil
        activeDownloadStagingDir = nil

        if let error = error {
            continuation.resume(throwing: IPhoneTransferError.downloadFailed(error.localizedDescription))
            return
        }

        if let savedFilename = options[ICDownloadOption.savedFilename.rawValue] as? String,
           let stagingDir = stagingDir {
            let candidate = stagingDir.appendingPathComponent(savedFilename)
            if FileManager.default.fileExists(atPath: candidate.path) {
                continuation.resume(returning: candidate)
                return
            }
        }

        if let stagingDir = stagingDir,
           let files = try? FileManager.default.contentsOfDirectory(at: stagingDir, includingPropertiesForKeys: nil),
           let first = files.first {
            continuation.resume(returning: first)
            return
        }

        continuation.resume(throwing: IPhoneTransferError.downloadFailed("Downloaded file not found in staging folder."))
    }
}
