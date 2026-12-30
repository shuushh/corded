import FileProvider
import Foundation

final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension {
    let domain: NSFileProviderDomain
    private let client = FileProviderADBClient.shared
    private let iphoneClient = FileProviderIPhoneClient.shared
    private let downloadGuard = FinderDownloadGuard()
    private let fetchSlotQueue = FetchSlotQueue(
        maxConcurrent: SharedConstants.FinderCachePolicy.maxConcurrentFetches
    )
    private let evictionScheduler: FinderEvictionScheduler
    private let bridgePollQueue = DispatchQueue(label: "com.corded.fileprovider.bridge-poll", qos: .userInitiated)

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        self.evictionScheduler = FinderEvictionScheduler(domain: domain)
        super.init()
        self.evictionScheduler.cleanupStaleTempFiles()
    }

    func invalidate() {
        client.yieldUSBToHostApp()
        iphoneClient.yieldToHostApp()
        evictionScheduler.evictAllTrackedImmediately()
        evictionScheduler.cleanupStaleTempFiles()
    }

    // MARK: - Item Metadata Lookup

    func item(
        for identifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, (any Error)?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)

        guard let parsed = CordedItemID(providerIdentifier: identifier) else {
            progress.completedUnitCount = 1
            completionHandler(nil, NSFileProviderError(.noSuchItem))
            return progress
        }

        switch parsed {
        case .root:
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else {
                    completionHandler(nil, CocoaError(.userCancelled))
                    return
                }
                let versionTag = FileProviderEnumerator.rootContainerVersionTag(using: self.client)
                progress.completedUnitCount = 1
                completionHandler(FileProviderItem(rootVersionTag: versionTag), nil)
            }

        case .statusNote(let kind):
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else {
                    completionHandler(nil, CocoaError(.userCancelled))
                    return
                }
                let activeKinds = FileProviderEnumerator.activeStatusNoteKinds(using: self.client, iphoneClient: self.iphoneClient)
                progress.completedUnitCount = 1
                if activeKinds.contains(kind) {
                    let totalCount = (kind == .iPhoneTruncated) ? self.iphoneClient.folderStats().totalOnDevice : 0
                    completionHandler(FileProviderItem(statusNote: kind, totalDeviceCount: totalCount), nil)
                } else {
                    completionHandler(nil, NSFileProviderError(.noSuchItem))
                }
            }

        case .folder(let relativePath):
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else {
                    completionHandler(nil, CocoaError(.userCancelled))
                    return
                }
                let norm = CordedItemID.normalize(relativePath)
                if SharedConstants.isHostAppActiveMarkerPresent {
                    self.iphoneClient.yieldToHostApp()
                    let snapshot = SharedCatalogStore.load()
                    let stats = FileProviderEnumerator.folderVersionStats(for: norm, in: snapshot.mediaItems)
                    progress.completedUnitCount = 1
                    if stats.count > 0 {
                        completionHandler(
                            FileProviderItem(
                                folderRelativePath: norm,
                                modificationDate: stats.latestDate,
                                versionTag: stats.versionTag
                            ),
                            nil
                        )
                    } else {
                        completionHandler(nil, NSFileProviderError(.noSuchItem))
                    }
                    return
                }
                if norm == "Media",
                   FinderSettingsStore.load().standaloneIPhoneFinderEnabled,
                   self.iphoneClient.hasAppleMobileUSBDevice() {
                    if case .ready(_, let latestDate, _, _) = self.iphoneClient.ensureReady(timeout: 7.0) {
                        let stats = self.iphoneClient.folderStats()
                        progress.completedUnitCount = 1
                        completionHandler(
                            FileProviderItem(
                                folderRelativePath: "Media",
                                modificationDate: latestDate ?? stats.latestDate,
                                versionTag: stats.versionTag
                            ),
                            nil
                        )
                        return
                    }
                }
                if case let .authorized(serial, _) = self.client.detectStatus() {
                    let remotePath = CordedItemID.remoteADBPath(for: norm)
                    if let entry = self.client.statEntry(serial: serial, remotePath: remotePath, expectedDirectory: true) {
                        progress.completedUnitCount = 1
                        completionHandler(FileProviderItem(remoteEntry: entry), nil)
                        return
                    }
                }
                progress.completedUnitCount = 1
                completionHandler(nil, NSFileProviderError(.noSuchItem))
            }

        case .file(let relativePath):
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else {
                    completionHandler(nil, CocoaError(.userCancelled))
                    return
                }
                let norm = CordedItemID.normalize(relativePath)

                if SharedConstants.isHostAppActiveMarkerPresent,
                   let rec = SharedCatalogStore.findRecord(normalizedRelativePath: norm) {
                    progress.completedUnitCount = 1
                    completionHandler(FileProviderItem(bridgeMediaRecord: rec), nil)
                    return
                }

                if !SharedConstants.isHostAppActiveMarkerPresent,
                   norm.hasPrefix("Media/"),
                   FinderSettingsStore.load().standaloneIPhoneFinderEnabled,
                   self.iphoneClient.hasAppleMobileUSBDevice() {
                    let safeName = String(norm.dropFirst("Media/".count))
                    if case .ready = self.iphoneClient.ensureReady(timeout: 7.0),
                       let entry = self.iphoneClient.cachedEntry(safeFilename: safeName) {
                        progress.completedUnitCount = 1
                        completionHandler(FileProviderItem(standaloneIPhoneEntry: entry), nil)
                        return
                    }
                }

                if !SharedConstants.isHostAppActiveMarkerPresent,
                   case let .authorized(serial, _) = self.client.detectStatus() {
                    let remotePath = CordedItemID.remoteADBPath(for: norm)
                    if let entry = self.client.statEntry(serial: serial, remotePath: remotePath, expectedDirectory: false) {
                        progress.completedUnitCount = 1
                        completionHandler(FileProviderItem(remoteEntry: entry), nil)
                        return
                    }
                }

                progress.completedUnitCount = 1
                completionHandler(nil, NSFileProviderError(.noSuchItem))
            }
        }

        return progress
    }

    // MARK: - On-Demand File Fetching (Quick Look, Open, Drag-Out Copy in Finder)

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, NSFileProviderItem?, (any Error)?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 100)

        guard let parsed = CordedItemID(providerIdentifier: itemIdentifier) else {
            completionHandler(nil, nil, NSFileProviderError(.noSuchItem))
            return progress
        }

        switch parsed {
        case .statusNote(let kind):
            let totalCount = (kind == .iPhoneTruncated) ? self.iphoneClient.folderStats().totalOnDevice : 0
            let filename = FileProviderStatusContent.filename(for: kind)
            let body = FileProviderStatusContent.bodyText(for: kind, totalDeviceCount: totalCount)
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("corded_fp_note_\(UUID().uuidString)_\(filename)", isDirectory: false)
            do {
                try Data(body.utf8).write(to: tempURL, options: .atomic)
                progress.completedUnitCount = 100
                completionHandler(tempURL, FileProviderItem(statusNote: kind, totalDeviceCount: totalCount), nil)
            } catch {
                completionHandler(nil, nil, error)
            }
            return progress

        case .file(let relativePath):
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else {
                    completionHandler(nil, nil, CocoaError(.userCancelled))
                    return
                }
                let norm = CordedItemID.normalize(relativePath)

                // Path A: Pull on demand through active Corded.app bridge (works for ADB Turbo, MTP & iPhone)
                if SharedConstants.isHostAppActiveMarkerPresent,
                   let rec = SharedCatalogStore.findRecord(normalizedRelativePath: norm) {
                    if progress.isCancelled {
                        completionHandler(nil, nil, CocoaError(.userCancelled))
                        return
                    }
                    if let sizeError = self.checkSingleFileSizeLimit(filename: rec.filename, fileSize: rec.fileSize) {
                        completionHandler(nil, nil, sizeError)
                        return
                    }
                    self.fetchSlotQueue.acquire(progress: progress) { [weak self] acquired in
                        guard let self, acquired else {
                            completionHandler(nil, nil, CocoaError(.userCancelled))
                            return
                        }
                        if let blockError = self.checkDownloadGuard(
                            itemIdentifier: itemIdentifier,
                            filename: rec.filename,
                            fileSize: rec.fileSize
                        ) {
                            self.fetchSlotQueue.release()
                            completionHandler(nil, nil, blockError)
                            return
                        }
                        self.fetchViaHostBridge(record: rec, progress: progress) { [weak self] url, item, error in
                            self?.fetchSlotQueue.release()
                            self?.downloadGuard.endFetch(
                                itemIdentifier: itemIdentifier,
                                fileSize: rec.fileSize,
                                succeeded: error == nil
                            )
                            if error == nil {
                                self?.evictionScheduler.recordMaterialized(
                                    identifier: itemIdentifier,
                                    fileSize: rec.fileSize
                                )
                            }
                            completionHandler(url, item, error)
                        }
                    }
                    return
                }

                // Path B1: Opt-in standalone iPhone pull via memory-bounded ImageCaptureCore when Corded.app is closed
                if !SharedConstants.isHostAppActiveMarkerPresent,
                   norm.hasPrefix("Media/"),
                   FinderSettingsStore.load().standaloneIPhoneFinderEnabled,
                   self.iphoneClient.hasAppleMobileUSBDevice() {
                    if progress.isCancelled {
                        completionHandler(nil, nil, CocoaError(.userCancelled))
                        return
                    }
                    let safeName = String(norm.dropFirst("Media/".count))
                    guard case .ready = self.iphoneClient.ensureReady(timeout: 7.0),
                          let entry = self.iphoneClient.cachedEntry(safeFilename: safeName) else {
                        completionHandler(nil, nil, NSFileProviderError(.noSuchItem))
                        return
                    }
                    if let sizeError = self.checkSingleFileSizeLimit(filename: entry.safeFilename, fileSize: entry.fileSize) {
                        completionHandler(nil, nil, sizeError)
                        return
                    }
                    let item = FileProviderItem(standaloneIPhoneEntry: entry)
                    self.fetchSlotQueue.acquire(progress: progress) { [weak self] acquired in
                        guard let self, acquired else {
                            completionHandler(nil, nil, CocoaError(.userCancelled))
                            return
                        }
                        if let blockError = self.checkDownloadGuard(
                            itemIdentifier: itemIdentifier,
                            filename: entry.safeFilename,
                            fileSize: entry.fileSize
                        ) {
                            self.fetchSlotQueue.release()
                            completionHandler(nil, nil, blockError)
                            return
                        }
                        self.iphoneClient.downloadFile(safeFilename: safeName, progress: progress) { [weak self] result in
                            self?.fetchSlotQueue.release()
                            switch result {
                            case .success(let localTempURL):
                                self?.downloadGuard.endFetch(
                                    itemIdentifier: itemIdentifier,
                                    fileSize: entry.fileSize,
                                    succeeded: true
                                )
                                self?.evictionScheduler.recordMaterialized(
                                    identifier: itemIdentifier,
                                    fileSize: entry.fileSize
                                )
                                completionHandler(localTempURL, item, nil)
                            case .failure(let error):
                                self?.downloadGuard.endFetch(
                                    itemIdentifier: itemIdentifier,
                                    fileSize: entry.fileSize,
                                    succeeded: false
                                )
                                if (error as NSError).domain == NSCocoaErrorDomain &&
                                   (error as NSError).code == CocoaError.userCancelled.rawValue {
                                    completionHandler(nil, nil, CocoaError(.userCancelled))
                                    return
                                }
                                let detail = error.localizedDescription
                                SharedConstants.postFinderGuardNotice("Finder could not download \"\(entry.safeFilename)\": \(detail)")
                                completionHandler(nil, nil, NSError(
                                    domain: NSFileProviderErrorDomain,
                                    code: NSFileProviderError.serverUnreachable.rawValue,
                                    userInfo: [
                                        NSLocalizedDescriptionKey: detail,
                                        NSLocalizedFailureReasonErrorKey: detail
                                    ]
                                ))
                            }
                        }
                    }
                    return
                }

                // Path B2: Direct ADB pull when Corded.app is closed
                if case let .authorized(serial, _) = self.client.detectStatus() {
                    if progress.isCancelled {
                        completionHandler(nil, nil, CocoaError(.userCancelled))
                        return
                    }
                    let remotePath = CordedItemID.remoteADBPath(for: norm)
                    guard let entry = self.client.statEntry(serial: serial, remotePath: remotePath, expectedDirectory: false) else {
                        completionHandler(nil, nil, NSFileProviderError(.noSuchItem))
                        return
                    }
                    if let sizeError = self.checkSingleFileSizeLimit(filename: entry.name, fileSize: entry.fileSize) {
                        completionHandler(nil, nil, sizeError)
                        return
                    }
                    let item = FileProviderItem(remoteEntry: entry)
                    self.fetchSlotQueue.acquire(progress: progress) { [weak self] acquired in
                        guard let self, acquired else {
                            completionHandler(nil, nil, CocoaError(.userCancelled))
                            return
                        }
                        if let blockError = self.checkDownloadGuard(
                            itemIdentifier: itemIdentifier,
                            filename: entry.name,
                            fileSize: entry.fileSize
                        ) {
                            self.fetchSlotQueue.release()
                            completionHandler(nil, nil, blockError)
                            return
                        }
                        self.client.pullFile(
                            serial: serial,
                            remotePath: remotePath,
                            expectedSize: entry.fileSize,
                            progress: progress
                        ) { [weak self] result in
                            self?.fetchSlotQueue.release()
                            switch result {
                            case .success(let localTempURL):
                                self?.downloadGuard.endFetch(
                                    itemIdentifier: itemIdentifier,
                                    fileSize: entry.fileSize,
                                    succeeded: true
                                )
                                self?.evictionScheduler.recordMaterialized(
                                    identifier: itemIdentifier,
                                    fileSize: entry.fileSize
                                )
                                completionHandler(localTempURL, item, nil)
                            case .failure(let error):
                                self?.downloadGuard.endFetch(
                                    itemIdentifier: itemIdentifier,
                                    fileSize: entry.fileSize,
                                    succeeded: false
                                )
                                if (error as NSError).domain == NSCocoaErrorDomain &&
                                   (error as NSError).code == CocoaError.userCancelled.rawValue {
                                    completionHandler(nil, nil, CocoaError(.userCancelled))
                                    return
                                }
                                let detail = error.localizedDescription
                                SharedConstants.postFinderGuardNotice("Finder could not download \"\(entry.name)\": \(detail)")
                                completionHandler(nil, nil, NSError(
                                    domain: NSFileProviderErrorDomain,
                                    code: NSFileProviderError.serverUnreachable.rawValue,
                                    userInfo: [
                                        NSLocalizedDescriptionKey: detail,
                                        NSLocalizedFailureReasonErrorKey: detail
                                    ]
                                ))
                            }
                        }
                    }
                    return
                }

                let unreachableMsg = "Connected phone is busy or unavailable. Check Corded or reconnect USB."
                SharedConstants.postFinderGuardNotice("Finder could not download \"\(norm)\": \(unreachableMsg)")
                completionHandler(nil, nil, NSError(
                    domain: NSFileProviderErrorDomain,
                    code: NSFileProviderError.serverUnreachable.rawValue,
                    userInfo: [
                        NSLocalizedDescriptionKey: unreachableMsg,
                        NSLocalizedFailureReasonErrorKey: unreachableMsg
                    ]
                ))
            }
            return progress

        case .root, .folder:
            completionHandler(nil, nil, NSFileProviderError(.noSuchItem))
            return progress
        }
    }

    private func fetchViaHostBridge(
        record rec: SharedMediaRecord,
        progress: Progress,
        completionHandler: @escaping (URL?, NSFileProviderItem?, (any Error)?) -> Void
    ) {
        guard let reqDir = SharedConstants.finderRequestsDirectoryURL,
              let respDir = SharedConstants.finderResponsesDirectoryURL,
              let stageDir = SharedConstants.finderStagingDirectoryURL else {
            completionHandler(nil, nil, NSFileProviderError(.noSuchItem))
            return
        }

        let reqID = UUID().uuidString
        let pullReq = FinderPullRequest(requestID: reqID, itemID: rec.id, createdAt: Date())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let reqURL = reqDir.appendingPathComponent("\(reqID).json", isDirectory: false)
        let cancelURL = reqDir.appendingPathComponent("\(reqID).cancel", isDirectory: false)
        let respURL = respDir.appendingPathComponent("\(reqID).json", isDirectory: false)

        do {
            let data = try encoder.encode(pullReq)
            try data.write(to: reqURL, options: .atomic)
        } catch {
            completionHandler(nil, nil, error)
            return
        }

        let deadline = Date().addingTimeInterval(120.0)
        let decoder = JSONDecoder()
        let timer = DispatchSource.makeTimerSource(queue: bridgePollQueue)
        let finishLock = NSLock()
        var finished = false

        func finishOnce(_ url: URL?, _ item: NSFileProviderItem?, _ error: (any Error)?) {
            let shouldComplete: Bool = finishLock.withLock {
                guard !finished else { return false }
                finished = true
                return true
            }
            guard shouldComplete else { return }
            timer.cancel()
            progress.cancellationHandler = nil
            completionHandler(url, item, error)
        }

        progress.cancellationHandler = { [weak self] in
            let work = {
                try? FileManager.default.removeItem(at: reqURL)
                try? FileManager.default.removeItem(at: respURL)
                try? Data("1".utf8).write(to: cancelURL, options: .atomic)
                finishOnce(nil, nil, CocoaError(.userCancelled))
            }
            if let self {
                self.bridgePollQueue.async(execute: work)
            } else {
                work()
            }
        }

        timer.schedule(deadline: .now() + 0.05, repeating: 0.12)
        timer.setEventHandler {
            if progress.isCancelled {
                try? FileManager.default.removeItem(at: reqURL)
                try? FileManager.default.removeItem(at: respURL)
                try? Data("1".utf8).write(to: cancelURL, options: .atomic)
                finishOnce(nil, nil, CocoaError(.userCancelled))
                return
            }

            if FileManager.default.fileExists(atPath: respURL.path),
               let respData = try? Data(contentsOf: respURL),
               let resp = try? decoder.decode(FinderPullResponse.self, from: respData) {
                try? FileManager.default.removeItem(at: respURL)
                if let stagedName = resp.stagedFilename {
                    let leafName = (stagedName as NSString).lastPathComponent
                    let stagedURL = stageDir.appendingPathComponent(leafName, isDirectory: false)
                    let tempURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("corded_fp_\(UUID().uuidString)_\(SafeFileTransfer.sanitizeFilename(rec.filename))")
                    do {
                        try SafeFileTransfer.ensureContained(url: stagedURL, inside: stageDir)
                        try FileManager.default.moveItem(at: stagedURL, to: tempURL)
                        // Touch temp file mtime to "now" so stale-temp cleanup never mistakes
                        // a photo's original EXIF date (months/years old) for an orphaned temp file!
                        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: tempURL.path)
                        progress.completedUnitCount = 100
                        finishOnce(tempURL, FileProviderItem(bridgeMediaRecord: rec), nil)
                    } catch {
                        let detail = error.localizedDescription
                        SharedConstants.postFinderGuardNotice("Finder could not finalize \"\(rec.filename)\": \(detail)")
                        finishOnce(nil, nil, NSError(
                            domain: NSFileProviderErrorDomain,
                            code: NSFileProviderError.serverUnreachable.rawValue,
                            userInfo: [
                                NSLocalizedDescriptionKey: detail,
                                NSLocalizedFailureReasonErrorKey: detail
                            ]
                        ))
                    }
                } else {
                    let detail = resp.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let message = (detail?.isEmpty == false) ? detail! : "Could not fetch file from connected phone."
                    SharedConstants.postFinderGuardNotice("Finder could not download \"\(rec.filename)\": \(message)")
                    finishOnce(nil, nil, NSError(
                        domain: NSFileProviderErrorDomain,
                        code: NSFileProviderError.serverUnreachable.rawValue,
                        userInfo: [
                            NSLocalizedDescriptionKey: message,
                            NSLocalizedFailureReasonErrorKey: message
                        ]
                    ))
                }
                return
            }

            if Date() >= deadline {
                try? FileManager.default.removeItem(at: reqURL)
                let timeoutMsg = "Timed out waiting for Corded to pull \"\(rec.filename)\" over USB."
                SharedConstants.postFinderGuardNotice(timeoutMsg)
                finishOnce(nil, nil, NSError(
                    domain: NSFileProviderErrorDomain,
                    code: NSFileProviderError.serverUnreachable.rawValue,
                    userInfo: [
                        NSLocalizedDescriptionKey: timeoutMsg,
                        NSLocalizedFailureReasonErrorKey: timeoutMsg
                    ]
                ))
            }
        }
        timer.resume()
    }

    private func checkSingleFileSizeLimit(filename: String, fileSize: Int64) -> NSError? {
        let safeBytes = max(fileSize, 0)
        guard safeBytes > SharedConstants.FinderCachePolicy.maxSingleFileBytes else { return nil }
        let sizeStr = ByteCountFormatter.string(fromByteCount: safeBytes, countStyle: .file)
        let message = "Skipped caching \"\(filename)\" (\(sizeStr)) in Finder to protect Mac storage (limit \(SharedConstants.FinderCachePolicy.maxSingleFileDisplay)). Open the Corded app to copy large videos directly."
        SharedConstants.postFinderGuardNotice(message)
        return NSError(
            domain: NSFileProviderErrorDomain,
            code: NSFileProviderError.cannotSynchronize.rawValue,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }

    // MARK: - Read-Only Safety Enforcement

    /// Uses `NSCocoaErrorDomain` (`fileWriteVolumeReadOnly`) as required by Apple's FileProvider framework
    /// (which rejects `NSPOSIXErrorDomain` with `[CRIT] Provider returned unsupported error`).
    private static var readOnlyError: NSError {
        NSError(
            domain: NSCocoaErrorDomain,
            code: CocoaError.fileWriteVolumeReadOnly.rawValue,
            userInfo: [
                NSLocalizedDescriptionKey: "Corded phone folders are read-only. Copy files to your Mac to edit or delete them."
            ]
        )
    }

    func createItem(
        basedOn itemTemplate: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, (any Error)?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        completionHandler(nil, [], false, Self.readOnlyError)
        progress.completedUnitCount = 1
        return progress
    }

    func modifyItem(
        _ item: NSFileProviderItem,
        baseVersion version: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, (any Error)?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        // If macOS/Finder only touched benign local metadata (e.g. lastUsedDate, xattrs, tags)
        // during a read/Quick Look/copy, acknowledge cleanly without rejecting so FPFS never pins
        // the item or its parent folder in a stuck `throttling` conflict state.
        let mutatesFileOrStructure =
            changedFields.contains(.contents) ||
            changedFields.contains(.filename) ||
            changedFields.contains(.parentItemIdentifier)
        if !mutatesFileOrStructure {
            // Resolve authoritative FileProviderItem so fileproviderd receives complete version/capabilities
            _ = self.item(for: item.itemIdentifier, request: request) { resolvedItem, _ in
                progress.completedUnitCount = 1
                completionHandler(resolvedItem ?? item, [], false, nil)
            }
            return progress
        }
        completionHandler(nil, [], false, Self.readOnlyError)
        progress.completedUnitCount = 1
        return progress
    }

    func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping ((any Error)?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        completionHandler(Self.readOnlyError)
        progress.completedUnitCount = 1
        return progress
    }

    private func checkDownloadGuard(
        itemIdentifier: NSFileProviderItemIdentifier,
        filename: String,
        fileSize: Int64
    ) -> NSError? {
        switch downloadGuard.beginFetch(itemIdentifier: itemIdentifier, filename: filename, fileSize: fileSize) {
        case .allowed:
            return nil
        case .blockedOversized(let message):
            SharedConstants.postFinderGuardNotice(message)
            return NSError(
                domain: NSFileProviderErrorDomain,
                code: NSFileProviderError.cannotSynchronize.rawValue,
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        case .blockedBulkDownload(let message):
            SharedConstants.postFinderGuardNotice(message)
            evictionScheduler.evictAllTrackedImmediately()
            return NSError(
                domain: NSFileProviderErrorDomain,
                code: NSFileProviderError.cannotSynchronize.rawValue,
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        }
    }

    func enumerator(
        for containerItemIdentifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest
    ) throws -> NSFileProviderEnumerator {
        FileProviderEnumerator(enumeratedItemIdentifier: containerItemIdentifier)
    }
}

// MARK: - Bulk Folder Download & Oversized File Circuit Breaker

private final class FinderDownloadGuard {
    enum Decision {
        case allowed
        case blockedOversized(String)
        case blockedBulkDownload(String)
    }

    private struct FetchRecord {
        let timestamp: Date
        let bytes: Int64
    }

    private let lock = NSLock()
    private var activeCount: Int = 0
    private var activeBytes: Int64 = 0
    private var recentFetches: [FetchRecord] = []
    private var bulkCooldownUntil: Date = .distantPast

    func beginFetch(
        itemIdentifier: NSFileProviderItemIdentifier,
        filename: String,
        fileSize: Int64
    ) -> Decision {
        let safeBytes = max(fileSize, 0)
        if safeBytes > SharedConstants.FinderCachePolicy.maxSingleFileBytes {
            let sizeStr = ByteCountFormatter.string(fromByteCount: safeBytes, countStyle: .file)
            return .blockedOversized(
                "Skipped caching \"\(filename)\" (\(sizeStr)) in Finder to protect Mac storage (limit \(SharedConstants.FinderCachePolicy.maxSingleFileDisplay)). Open the Corded app to copy large videos directly."
            )
        }

        let now = Date()
        return lock.withLock {
            if now < bulkCooldownUntil {
                return .blockedBulkDownload(
                    "Blocked bulk Finder download to prevent Mac storage bloat. Open the Corded app to copy whole folders or months directly without caching."
                )
            }

            let cutoff = now.addingTimeInterval(-SharedConstants.FinderCachePolicy.burstWindowSeconds)
            recentFetches.removeAll { $0.timestamp < cutoff }

            let recentCount = recentFetches.count
            let recentByteTotal = recentFetches.reduce(Int64(0)) { $0 + $1.bytes }

            // Concurrency is queued cleanly via `fetchConcurrencySemaphore`; only trip the bulk
            // storage-protection circuit breaker when actual file count or byte volume exceeds limits.
            let tooManyFilesInBurst = (recentCount + activeCount) >= SharedConstants.FinderCachePolicy.maxFilesPerBurstWindow
            let tooManyBytesInBurst = (recentByteTotal + activeBytes + safeBytes) > SharedConstants.FinderCachePolicy.maxBytesPerBurstWindow

            if tooManyFilesInBurst || tooManyBytesInBurst {
                bulkCooldownUntil = now.addingTimeInterval(SharedConstants.FinderCachePolicy.bulkCooldownSeconds)
                return .blockedBulkDownload(
                    "Blocked bulk Finder download to protect your Mac's disk space. Open the Corded app to copy whole folders (like Camera) directly without filling Finder's hidden cache."
                )
            }

            activeCount += 1
            activeBytes += safeBytes
            return .allowed
        }
    }

    func endFetch(itemIdentifier: NSFileProviderItemIdentifier, fileSize: Int64, succeeded: Bool) {
        let safeBytes = max(fileSize, 0)
        let now = Date()
        lock.withLock {
            activeCount = max(0, activeCount - 1)
            activeBytes = max(0, activeBytes - safeBytes)
            if succeeded {
                recentFetches.append(FetchRecord(timestamp: now, bytes: safeBytes))
            }
        }
    }
}

// MARK: - Automatic Materialized Cache Eviction (`NSFileProviderManager.evictItem`)

private final class FinderEvictionScheduler {
    private struct TrackedItem {
        let identifier: NSFileProviderItemIdentifier
        let fetchedAt: Date
        let fileSize: Int64
        var retryCount: Int
        var workItem: DispatchWorkItem?
    }

    private let domain: NSFileProviderDomain
    private let queue = DispatchQueue(label: "com.corded.fileprovider.eviction", qos: .utility)
    private let lock = NSLock()
    private var tracked: [NSFileProviderItemIdentifier: TrackedItem] = [:]
    private var lastTempCleanupDate: Date = .distantPast

    init(domain: NSFileProviderDomain) {
        self.domain = domain
    }

    func recordMaterialized(identifier: NSFileProviderItemIdentifier, fileSize: Int64) {
        let now = Date()
        let overflowIDs: [NSFileProviderItemIdentifier] = lock.withLock {
            tracked[identifier]?.workItem?.cancel()
            tracked[identifier] = TrackedItem(
                identifier: identifier,
                fetchedAt: now,
                fileSize: max(fileSize, 0),
                retryCount: 0,
                workItem: nil
            )

            // If soft cache budget is exceeded, immediately evict oldest items (excluding this newly fetched one)
            let totalBytes = tracked.values.reduce(Int64(0)) { $0 + $1.fileSize }
            guard tracked.count > SharedConstants.FinderCachePolicy.maxSoftCachedItems
                    || totalBytes > SharedConstants.FinderCachePolicy.maxSoftCachedBytes else {
                return []
            }

            let candidates = tracked.values
                .filter { $0.identifier != identifier }
                .sorted { $0.fetchedAt < $1.fetchedAt }

            var runningCount = tracked.count
            var runningBytes = totalBytes
            var toEvict: [NSFileProviderItemIdentifier] = []

            for candidate in candidates {
                if runningCount <= SharedConstants.FinderCachePolicy.maxSoftCachedItems
                    && runningBytes <= SharedConstants.FinderCachePolicy.maxSoftCachedBytes {
                    break
                }
                toEvict.append(candidate.identifier)
                runningCount -= 1
                runningBytes -= candidate.fileSize
            }
            return toEvict
        }

        scheduleEviction(for: identifier, delay: SharedConstants.FinderCachePolicy.autoEvictDelaySeconds)
        for oldID in overflowIDs {
            attemptEviction(for: oldID)
        }
        let shouldSweep = lock.withLock { () -> Bool in
            guard Date().timeIntervalSince(lastTempCleanupDate) >= 300.0 else { return false }
            lastTempCleanupDate = Date()
            return true
        }
        if shouldSweep {
            cleanupStaleTempFiles()
        }
    }

    func evictAllTrackedImmediately() {
        let ids: [NSFileProviderItemIdentifier] = lock.withLock {
            for (_, item) in tracked {
                item.workItem?.cancel()
            }
            return Array(tracked.keys)
        }
        for id in ids {
            attemptEviction(for: id)
        }
    }

    private func scheduleEviction(for identifier: NSFileProviderItemIdentifier, delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            self?.attemptEviction(for: identifier)
        }
        lock.withLock {
            tracked[identifier]?.workItem?.cancel()
            tracked[identifier]?.workItem = work
        }
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func attemptEviction(for identifier: NSFileProviderItemIdentifier) {
        guard let manager = NSFileProviderManager(for: domain) else { return }
        manager.evictItem(identifier: identifier) { [weak self] error in
            guard let self else { return }
            if error == nil {
                self.lock.withLock {
                    self.tracked[identifier]?.workItem?.cancel()
                    self.tracked.removeValue(forKey: identifier)
                }
                return
            }

            let nsErr = error as NSError?
            // Item already removed or not materialized -> stop tracking
            if nsErr?.domain == NSFileProviderErrorDomain,
               nsErr?.code == NSFileProviderError.noSuchItem.rawValue {
                self.lock.withLock {
                    self.tracked.removeValue(forKey: identifier)
                }
                return
            }

            // Likely still open in Quick Look or being copied (`EBUSY` / `nonEvictable`) -> retry with backoff
            let nextDelay: TimeInterval? = self.lock.withLock {
                guard var entry = self.tracked[identifier] else { return nil }
                entry.retryCount += 1
                self.tracked[identifier] = entry
                switch entry.retryCount {
                case 1: return 45.0
                case 2: return 90.0
                case 3: return 180.0
                case 4...6: return 300.0
                default:
                    self.tracked.removeValue(forKey: identifier)
                    return nil
                }
            }
            if let nextDelay {
                self.scheduleEviction(for: identifier, delay: nextDelay)
            }
        }
    }

    func cleanupStaleTempFiles() {
        queue.async {
            let fm = FileManager.default
            let tmpDir = fm.temporaryDirectory
            guard let entries = try? fm.contentsOfDirectory(
                at: tmpDir,
                includingPropertiesForKeys: [.contentModificationDateKey, .addedToDirectoryDateKey, .creationDateKey],
                options: [.skipsHiddenFiles]
            ) else { return }

            let cutoff = Date().addingTimeInterval(-600.0)
            for url in entries {
                // Only clean up Corded-prefixed temp files/dirs so we never touch Apple framework temp files
                let name = url.lastPathComponent
                guard name.hasPrefix("corded_fp_") else { continue }
                let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .addedToDirectoryDateKey, .creationDateKey])
                let dates = [vals?.addedToDirectoryDate, vals?.contentModificationDate, vals?.creationDate].compactMap { $0 }
                let newest = dates.max() ?? .distantFuture
                if newest < cutoff {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }
}

/// Non-blocking async concurrency gate for Finder file fetches (no GCD worker thread polling).
private final class FetchSlotQueue {
    private final class Waiter {
        let progress: Progress
        let handler: (Bool) -> Void
        var completed = false

        init(progress: Progress, handler: @escaping (Bool) -> Void) {
            self.progress = progress
            self.handler = handler
        }
    }

    private let maxConcurrent: Int
    private let lock = NSLock()
    private var activeCount = 0
    private var waiters: [Waiter] = []
    private let dispatchQueue = DispatchQueue(label: "com.corded.fileprovider.fetch-slots", qos: .userInitiated, attributes: .concurrent)

    init(maxConcurrent: Int) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    func acquire(progress: Progress, completion: @escaping (Bool) -> Void) {
        let waiter = Waiter(progress: progress, handler: completion)

        let grantImmediately: Bool = lock.withLock {
            if progress.isCancelled {
                waiter.completed = true
                return false
            }
            if activeCount < maxConcurrent {
                activeCount += 1
                waiter.completed = true
                return true
            }
            waiters.append(waiter)
            return false
        }

        if grantImmediately {
            completion(true)
            return
        }

        if progress.isCancelled {
            completion(false)
            return
        }

        progress.cancellationHandler = { [weak self, weak waiter] in
            guard let self, let waiter else { return }
            let shouldFail: Bool = self.lock.withLock {
                guard !waiter.completed else { return false }
                waiter.completed = true
                self.waiters.removeAll { $0 === waiter }
                return true
            }
            if shouldFail {
                waiter.handler(false)
            }
        }
    }

    func release() {
        let nextWaiter: Waiter? = lock.withLock {
            while !waiters.isEmpty {
                let candidate = waiters.removeFirst()
                if candidate.completed || candidate.progress.isCancelled {
                    if !candidate.completed {
                        candidate.completed = true
                        let failHandler = candidate.handler
                        dispatchQueue.async { failHandler(false) }
                    }
                    continue
                }
                candidate.completed = true
                candidate.progress.cancellationHandler = nil
                return candidate
            }
            activeCount = max(0, activeCount - 1)
            return nil
        }

        if let nextWaiter {
            dispatchQueue.async {
                nextWaiter.handler(true)
            }
        }
    }
}
