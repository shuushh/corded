import CryptoKit
import FileProvider
import Foundation

final class FileProviderEnumerator: NSObject, NSFileProviderEnumerator {
    private let enumeratedItemIdentifier: NSFileProviderItemIdentifier
    private let client = FileProviderADBClient.shared
    private let iphoneClient = FileProviderIPhoneClient.shared

    /// Bounded in-memory cache mapping compact SHA-256 sync anchors to their full item ID sets
    /// so `enumerateChanges` computes exact deletions even for folders with thousands of files.
    private static let anchorCacheLock = NSLock()
    private static var anchorIDCache: [String: Set<String>] = [:]
    private static var anchorOrder: [String] = []
    private static let maxCachedAnchors = 64
    private static var cachedKnownRootIDs: Set<String>?
    private static let maxKnownRootIDs = 256

    private struct CachedRootSummary {
        let timestamp: Date
        let versionTag: String
        let activeNoteKinds: Set<CordedStatusNoteKind>
    }
    private static var cachedRootSummary: CachedRootSummary?

    static func clearMemoryCaches() {
        anchorCacheLock.withLock {
            anchorIDCache.removeAll(keepingCapacity: false)
            anchorOrder.removeAll(keepingCapacity: false)
            cachedRootSummary = nil
        }
    }

    /// Seeded list of common Android/iPhone root folder IDs + status notes so even folders created
    /// in an earlier extension process are always explicitly deleted on device switch.
    private static let seededRootItemIDs: Set<String> = {
        let commonFolders = [
            "DCIM", "Pictures", "Movies", "Download", "Downloads",
            "Documents", "Music", "Recordings", "Podcasts", "Audiobooks",
            "Alarms", "Notifications", "Ringtones", "Media"
        ]
        var ids = Set(commonFolders.map { CordedItemID.folder(relativePath: $0).providerIdentifier.rawValue })
        ids.formUnion(CordedItemID.allStatusNoteRawIDs)
        return ids
    }()

    private static var knownRootIDsFileURL: URL? {
        SharedConstants.sharedContainerURL?.appendingPathComponent("fp_known_root_ids.json", isDirectory: false)
    }

    private static func loadKnownRootIDs() -> Set<String> {
        anchorCacheLock.withLock {
            if let cached = cachedKnownRootIDs {
                return cached
            }
            var ids = seededRootItemIDs
            if let url = knownRootIDsFileURL,
               let data = try? Data(contentsOf: url),
               let saved = try? JSONDecoder().decode([String].self, from: data) {
                ids.formUnion(saved)
            }
            cachedKnownRootIDs = ids
            return ids
        }
    }

    private static func recordKnownRootIDs(_ newIDs: Set<String>) {
        guard !newIDs.isEmpty else { return }
        anchorCacheLock.withLock {
            var merged = cachedKnownRootIDs ?? {
                var ids = seededRootItemIDs
                if let url = knownRootIDsFileURL,
                   let data = try? Data(contentsOf: url),
                   let saved = try? JSONDecoder().decode([String].self, from: data) {
                    ids.formUnion(saved)
                }
                return ids
            }()
            let beforeCount = merged.count
            merged.formUnion(newIDs)
            if merged.count > maxKnownRootIDs {
                // Keep seeded + newest live IDs so the persisted set never grows unboundedly
                merged = seededRootItemIDs.union(newIDs)
            }
            cachedKnownRootIDs = merged
            guard merged.count != beforeCount, let url = knownRootIDsFileURL else { return }
            if let data = try? JSONEncoder().encode(Array(merged).sorted()) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private static func currentRootSummary() -> CachedRootSummary {
        let now = Date()
        if let hit = anchorCacheLock.withLock({ () -> CachedRootSummary? in
            guard let summary = cachedRootSummary, now.timeIntervalSince(summary.timestamp) < 1.5 else {
                return nil
            }
            return summary
        }) {
            return hit
        }

        let enumerator = FileProviderEnumerator(enumeratedItemIdentifier: .rootContainer)
        let items = enumerator.currentRootItems()
        let devTag = enumerator.currentDeviceTag()
        var hasher = SHA256()
        var activeKinds = Set<CordedStatusNoteKind>()
        for item in items.sorted(by: { $0.itemIdentifier.rawValue < $1.itemIdentifier.rawValue }) {
            hasher.update(data: Data(item.itemIdentifier.rawValue.utf8))
            hasher.update(data: Data([0x1F]))
            hasher.update(data: item.itemVersion.contentVersion)
            hasher.update(data: Data([0x0A]))
            if case .statusNote(let kind) = CordedItemID(providerIdentifier: item.itemIdentifier) {
                activeKinds.insert(kind)
            }
        }
        let digest = hasher.finalize().prefix(6).map { String(format: "%02x", $0) }.joined()
        let summary = CachedRootSummary(
            timestamp: now,
            versionTag: "root-v8-\(devTag)-\(digest)-n\(items.count)",
            activeNoteKinds: activeKinds
        )
        anchorCacheLock.withLock {
            cachedRootSummary = summary
        }
        return summary
    }

    static func rootContainerVersionTag(using client: FileProviderADBClient = .shared) -> String {
        currentRootSummary().versionTag
    }

    init(enumeratedItemIdentifier: NSFileProviderItemIdentifier) {
        self.enumeratedItemIdentifier = enumeratedItemIdentifier
        super.init()
    }

    func invalidate() {}

    private static let pageSize = 500

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else {
                observer.finishEnumeratingWithError(CocoaError(.userCancelled))
                return
            }

            do {
                let allItems = try self.resolveItemsForCurrentContainer()
                let offset = Self.decodePageOffset(page)
                guard offset < allItems.count else {
                    observer.finishEnumerating(upTo: nil)
                    return
                }
                let end = min(offset + Self.pageSize, allItems.count)
                let slice = Array(allItems[offset..<end])
                observer.didEnumerate(slice)
                if end < allItems.count {
                    observer.finishEnumerating(upTo: NSFileProviderPage(Data("offset:\(end)".utf8)))
                } else {
                    observer.finishEnumerating(upTo: nil)
                }
            } catch {
                observer.finishEnumeratingWithError(error)
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else {
                observer.finishEnumeratingWithError(CocoaError(.userCancelled))
                return
            }
            let prevRaw = String(data: anchor.rawValue, encoding: .utf8) ?? ""
            let currItems: [FileProviderItem]
            let currDevTag: String
            do {
                (currItems, currDevTag) = try self.resolveItemsAndDeviceTagForCurrentContainer()
            } catch {
                observer.finishEnumeratingWithError(error)
                return
            }

            let newAnchor = self.makeAnchor(from: currItems, deviceTag: currDevTag)
            let newRaw = String(data: newAnchor.rawValue, encoding: .utf8) ?? ""

            guard prevRaw != newRaw else {
                observer.finishEnumeratingChanges(upTo: newAnchor, moreComing: false)
                return
            }

            let currIDs = Set(currItems.map { $0.itemIdentifier.rawValue })
            let isRootOrWorkingSet = (self.enumeratedItemIdentifier == .rootContainer || self.enumeratedItemIdentifier == .workingSet)

            // For `.rootContainer` and `.workingSet`, ALWAYS explicitly delete any stale root folder IDs
            // or status notes (persisted across extension restarts) that are no longer in the active root!
            // In macOS FPFS, `.syncAnchorExpired` on `.workingSet` alone does NOT delete stale root folders
            // created by an earlier extension process — explicit `didDeleteItems` guarantees immediate removal.
            var staleRootDeletes: [NSFileProviderItemIdentifier] = []
            if isRootOrWorkingSet {
                // Reuse already-resolved root items instead of re-probing ADB/iPhone a second time
                let liveRootIDs: Set<String>
                if self.enumeratedItemIdentifier == .rootContainer {
                    liveRootIDs = currIDs
                } else {
                    liveRootIDs = Set(
                        currItems
                            .filter { $0.parentItemIdentifier == .rootContainer }
                            .map { $0.itemIdentifier.rawValue }
                    )
                }
                Self.recordKnownRootIDs(liveRootIDs)
                let allKnownRootIDs = Self.loadKnownRootIDs()
                staleRootDeletes = allKnownRootIDs
                    .subtracting(liveRootIDs)
                    .map { NSFileProviderItemIdentifier($0) }
            }

            // `.rootContainer` always has a small number of top-level items — deliver exact deletions +
            // updates directly instead of expiring, so Finder immediately clears old Android folders.
            if self.enumeratedItemIdentifier == .rootContainer {
                var deleted = staleRootDeletes
                if let prevIDs = Self.cachedIDs(forAnchor: prevRaw) {
                    deleted.append(contentsOf: prevIDs.subtracting(currIDs).map { NSFileProviderItemIdentifier($0) })
                }
                let uniqueDeleted = Array(Set(deleted))
                if !uniqueDeleted.isEmpty {
                    observer.didDeleteItems(withIdentifiers: uniqueDeleted)
                }
                if !currItems.isEmpty {
                    observer.didUpdate(currItems)
                }
                observer.finishEnumeratingChanges(upTo: newAnchor, moreComing: false)
                return
            }

            let prevDevTag = Self.extractDeviceTag(fromAnchor: prevRaw)
            let prevCachedIDs = Self.cachedIDs(forAnchor: prevRaw)
            let canDeliverDirectWorkingSetDelta =
                self.enumeratedItemIdentifier == .workingSet &&
                prevDevTag == currDevTag &&
                prevCachedIDs != nil &&
                currItems.count <= Self.pageSize

            if canDeliverDirectWorkingSetDelta {
                var deleted = staleRootDeletes
                if let prevCachedIDs {
                    deleted.append(contentsOf: prevCachedIDs.subtracting(currIDs).map { NSFileProviderItemIdentifier($0) })
                }
                let uniqueDeleted = Array(Set(deleted))
                if !uniqueDeleted.isEmpty {
                    observer.didDeleteItems(withIdentifiers: uniqueDeleted)
                }
                if !currItems.isEmpty {
                    observer.didUpdate(currItems)
                }
                observer.finishEnumeratingChanges(upTo: newAnchor, moreComing: false)
                return
            }

            // For `.workingSet`, whenever the device/mode changed, the anchor cache was cleared (e.g.
            // after an extension restart), or the working set is large (>500 items), deliver explicit
            // stale root deletions first with `moreComing: true`, then expire on the next call so
            // `fileproviderd` cleanly re-enumerates without leaving nested ghost folders behind.
            let isPostClearAnchor = prevRaw.hasPrefix("v8|cleared|\(currDevTag)|")
            if self.enumeratedItemIdentifier == .workingSet,
               !isPostClearAnchor,
               !staleRootDeletes.isEmpty {
                observer.didDeleteItems(withIdentifiers: Array(Set(staleRootDeletes)))
                let clearedAnchor = NSFileProviderSyncAnchor(Data("v8|cleared|\(currDevTag)|\(UUID().uuidString.prefix(8))".utf8))
                observer.finishEnumeratingChanges(upTo: clearedAnchor, moreComing: true)
                return
            }

            guard let prevDevTag,
                  prevDevTag == currDevTag,
                  let prevIDs = prevCachedIDs,
                  currItems.count <= Self.pageSize else {
                observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
                return
            }

            var deleted = prevIDs.subtracting(currIDs).map { NSFileProviderItemIdentifier($0) }
            for noteRawID in CordedItemID.allStatusNoteRawIDs where !currIDs.contains(noteRawID) {
                deleted.append(NSFileProviderItemIdentifier(noteRawID))
            }

            let uniqueDeleted = Array(Set(deleted))
            if !uniqueDeleted.isEmpty {
                observer.didDeleteItems(withIdentifiers: uniqueDeleted)
            }
            if !currItems.isEmpty {
                observer.didUpdate(currItems)
            }
            observer.finishEnumeratingChanges(upTo: newAnchor, moreComing: false)
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else {
                completionHandler(nil)
                return
            }
            guard let (items, devTag) = try? self.resolveItemsAndDeviceTagForCurrentContainer() else {
                completionHandler(nil)
                return
            }
            completionHandler(self.makeAnchor(from: items, deviceTag: devTag))
        }
    }

    private func resolveItemsForCurrentContainer() throws -> [FileProviderItem] {
        try resolveItemsAndDeviceTagForCurrentContainer().items
    }

    private func resolveItemsAndDeviceTagForCurrentContainer() throws -> (items: [FileProviderItem], deviceTag: String) {
        let devTag = currentDeviceTag()
        if enumeratedItemIdentifier == .rootContainer {
            return (currentRootItems(), devTag)
        }
        if enumeratedItemIdentifier == .workingSet {
            return (currentWorkingSetItems(), devTag)
        }
        if let parsed = CordedItemID(providerIdentifier: enumeratedItemIdentifier),
           case let .folder(relativePath) = parsed {
            return (try currentChildren(ofFolder: relativePath), devTag)
        }
        return ([], devTag)
    }

    private func currentDeviceTag() -> String {
        if SharedConstants.isHostAppActiveMarkerPresent {
            let snapshot = SharedCatalogStore.load()
            if snapshot.devices.isEmpty {
                return Self.shortHash("host:none:unauth=\(snapshot.adbUnauthorized)")
            }
            let sig = snapshot.devices
                .map { "\($0.id):\($0.kind.rawValue):\($0.transport.rawValue)" }
                .sorted()
                .joined(separator: ",")
            return Self.shortHash("host:\(sig)")
        }

        let adbTag: String
        switch client.detectStatus() {
        case .authorized(let serial, _):
            adbTag = "adb:auth:\(serial)"
        case .unauthorized(let serial):
            adbTag = "adb:unauth:\(serial)"
        case .disconnected:
            adbTag = "adb:none"
        }

        let standaloneIPhone = FinderSettingsStore.load().standaloneIPhoneFinderEnabled
        let hasApple = iphoneClient.hasAppleMobileUSBDevice()
        let iphoneTag: String
        if !hasApple {
            iphoneTag = "ic:none"
        } else if standaloneIPhone {
            iphoneTag = "ic:on:\(iphoneClient.currentDeviceSignature())"
        } else {
            iphoneTag = "ic:off:present"
        }
        return Self.shortHash("\(adbTag)|\(iphoneTag)")
    }

    private static func shortHash(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    private static func extractDeviceTag(fromAnchor anchor: String) -> String? {
        // Format: v8|<containerHash>|<devTag>|<itemsDigest>|n=<count>
        let parts = anchor.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count >= 5, parts[0] == "v8" else { return nil }
        return String(parts[2])
    }

    private static func decodePageOffset(_ page: NSFileProviderPage) -> Int {
        guard !page.rawValue.isEmpty,
              let str = String(data: page.rawValue, encoding: .utf8),
              str.hasPrefix("offset:"),
              let value = Int(str.dropFirst("offset:".count)),
              value >= 0 else {
            return 0
        }
        return value
    }

    // MARK: - Unified Resolution (Bridge First -> Direct ADB Fallback)

    /// Determines which placeholder/info status `.txt` notes should currently exist at the root.
    static func activeStatusNoteKinds(
        using client: FileProviderADBClient = .shared,
        iphoneClient: FileProviderIPhoneClient = .shared
    ) -> Set<CordedStatusNoteKind> {
        currentRootSummary().activeNoteKinds
    }

    private func currentRootItems() -> [FileProviderItem] {
        let snapshot = SharedCatalogStore.load()

        // Path A: Corded.app is active — use live synced catalog & yield both standalone USB clients
        if SharedConstants.isHostAppActiveMarkerPresent {
            client.yieldUSBToHostApp()
            iphoneClient.yieldToHostApp()
            if !snapshot.mediaItems.isEmpty {
                let topFolders = extractImmediateChildFolders(parentPath: "", from: snapshot.mediaItems)
                let items = topFolders.map { folderPath in
                    let stats = Self.folderVersionStats(for: folderPath, in: snapshot.mediaItems)
                    return FileProviderItem(
                        folderRelativePath: folderPath,
                        modificationDate: stats.latestDate,
                        versionTag: stats.versionTag
                    )
                }
                Self.recordKnownRootIDs(Set(items.map { $0.itemIdentifier.rawValue }))
                return items
            }
            // If an iPhone is connected (still loading or empty), do NOT show Android ADB Turbo placeholder
            if snapshot.devices.contains(where: { $0.kind == .iPhone }) {
                return []
            }
            return [FileProviderItem(statusNote: snapshot.adbUnauthorized ? .adbUnauthorized : .disconnected)]
        }

        // Path B: Corded.app is closed — support standalone ADB (Android) + opt-in standalone ImageCapture (iPhone)
        var items: [FileProviderItem] = []

        let adbStatus = client.detectStatus()
        switch adbStatus {
        case .authorized(let serial, _):
            let folders = client.listRootFolders(serial: serial)
            items.append(contentsOf: folders.map { FileProviderItem(remoteEntry: $0) })
        case .unauthorized:
            items.append(FileProviderItem(statusNote: .adbUnauthorized))
        case .disconnected:
            break
        }

        let hasAppleUSB = iphoneClient.hasAppleMobileUSBDevice()
        let standaloneIPhoneEnabled = FinderSettingsStore.load().standaloneIPhoneFinderEnabled

        if hasAppleUSB {
            if standaloneIPhoneEnabled {
                switch iphoneClient.ensureReady(timeout: 7.0) {
                case .ready(_, let latestDate, let wasTruncated, let totalOnDevice):
                    let stats = iphoneClient.folderStats()
                    items.append(FileProviderItem(
                        folderRelativePath: "Media",
                        modificationDate: latestDate ?? stats.latestDate,
                        versionTag: stats.versionTag
                    ))
                    if wasTruncated {
                        items.append(FileProviderItem(statusNote: .iPhoneTruncated, totalDeviceCount: totalOnDevice))
                    }
                case .locked:
                    items.append(FileProviderItem(statusNote: .iPhoneLocked))
                case .loading:
                    items.append(FileProviderItem(statusNote: .iPhoneLoading))
                case .empty, .error:
                    if items.isEmpty {
                        items.append(FileProviderItem(statusNote: .iPhoneLocked))
                    }
                case .disconnected:
                    break
                }
            } else {
                iphoneClient.yieldToHostApp()
                if items.isEmpty {
                    items.append(FileProviderItem(statusNote: .iPhoneOpenApp))
                }
            }
        } else {
            iphoneClient.yieldToHostApp()
        }

        if items.isEmpty {
            return [FileProviderItem(statusNote: .disconnected)]
        }

        let deduped = Self.deduplicateByID(items)
        Self.recordKnownRootIDs(Set(deduped.map { $0.itemIdentifier.rawValue }))
        return deduped
    }

    /// Working-set enumeration used by `fileproviderd` to track domain-wide changes.
    /// In Path A (host app active), includes all discovered folders (with deterministic child-count/date
    /// versions) and files so nested folders like `DCIM/DJI Album` update immediately in Finder.
    /// In Path B (standalone ADB / standalone iPhone), reports ONLY root items so `fileproviderd`
    /// never eagerly pulls 25,000+ items into RAM/SQLite until the user opens a folder.
    private func currentWorkingSetItems() -> [FileProviderItem] {
        let snapshot = SharedCatalogStore.load()

        if SharedConstants.isHostAppActiveMarkerPresent {
            client.yieldUSBToHostApp()
            iphoneClient.yieldToHostApp()
            guard !snapshot.mediaItems.isEmpty else {
                if snapshot.devices.contains(where: { $0.kind == .iPhone }) {
                    return []
                }
                return [FileProviderItem(statusNote: snapshot.adbUnauthorized ? .adbUnauthorized : .disconnected)]
            }

            let allFolders = extractAllFolderPaths(from: snapshot.mediaItems)
            var items: [FileProviderItem] = allFolders.map { folderPath in
                let stats = Self.folderVersionStats(for: folderPath, in: snapshot.mediaItems)
                return FileProviderItem(
                    folderRelativePath: folderPath,
                    modificationDate: stats.latestDate,
                    versionTag: stats.versionTag
                )
            }
            items.append(contentsOf: snapshot.mediaItems.map { FileProviderItem(bridgeMediaRecord: $0) })
            return Self.deduplicateByID(items)
        }

        return currentRootItems()
    }

    private func currentChildren(ofFolder relativePath: String) throws -> [FileProviderItem] {
        let norm = CordedItemID.normalize(relativePath)
        let snapshot = SharedCatalogStore.load()

        if SharedConstants.isHostAppActiveMarkerPresent {
            client.yieldUSBToHostApp()
            iphoneClient.yieldToHostApp()
            // Never report an empty subfolder while the host app hasn't populated its catalog yet;
            // returning `.serverUnreachable` prevents `fileproviderd` from permanently caching it empty.
            guard !snapshot.mediaItems.isEmpty else {
                throw NSFileProviderError(.serverUnreachable)
            }
            let subFolders = extractImmediateChildFolders(parentPath: norm, from: snapshot.mediaItems)
            let directFiles = snapshot.mediaItems.filter {
                CordedItemID.normalize($0.folderPath) == norm
            }
            var items = subFolders.map { folderPath in
                let stats = Self.folderVersionStats(for: folderPath, in: snapshot.mediaItems)
                return FileProviderItem(
                    folderRelativePath: folderPath,
                    modificationDate: stats.latestDate,
                    versionTag: stats.versionTag
                )
            }
            items.append(contentsOf: directFiles.map { FileProviderItem(bridgeMediaRecord: $0) })
            return Self.deduplicateByID(items)
        }

        // Path B (standalone iPhone): enumerate bounded `Media` catalog directly via ImageCaptureCore
        if norm == "Media",
           FinderSettingsStore.load().standaloneIPhoneFinderEnabled,
           iphoneClient.hasAppleMobileUSBDevice() {
            switch iphoneClient.ensureReady(timeout: 7.0) {
            case .ready:
                let entries = iphoneClient.cachedEntries()
                return Self.deduplicateByID(entries.map { FileProviderItem(standaloneIPhoneEntry: $0) })
            case .locked, .loading, .empty, .error, .disconnected:
                throw NSFileProviderError(.serverUnreachable)
            }
        }

        guard case let .authorized(serial, _) = client.detectStatus() else {
            throw NSFileProviderError(.serverUnreachable)
        }
        let remoteDir = CordedItemID.remoteADBPath(for: norm)
        do {
            let entries = try client.listDirectoryThrowing(serial: serial, remoteDirectory: remoteDir)
            return Self.deduplicateByID(entries.map { FileProviderItem(remoteEntry: $0) })
        } catch {
            throw NSFileProviderError(.serverUnreachable)
        }
    }

    private static func deduplicateByID(_ items: [FileProviderItem]) -> [FileProviderItem] {
        var seen = Set<String>()
        seen.reserveCapacity(items.count)
        return items.filter { seen.insert($0.itemIdentifier.rawValue).inserted }
    }

    static func folderVersionStats(
        for folderPath: String,
        in records: [SharedMediaRecord]
    ) -> (count: Int, latestDate: Date?, versionTag: String) {
        let norm = CordedItemID.normalize(folderPath)
        let prefix = norm.isEmpty ? "" : norm + "/"
        var count = 0
        var latestDate: Date?

        for rec in records {
            let recFolder = CordedItemID.normalize(rec.folderPath)
            if recFolder == norm || (!prefix.isEmpty && recFolder.hasPrefix(prefix)) {
                count += 1
                if let current = latestDate {
                    if rec.creationDate > current { latestDate = rec.creationDate }
                } else {
                    latestDate = rec.creationDate
                }
            }
        }

        let ts = Int(latestDate?.timeIntervalSince1970 ?? 0)
        return (count, latestDate, "c\(count)-t\(ts)")
    }

    private func extractAllFolderPaths(from records: [SharedMediaRecord]) -> [String] {
        var allPaths = Set<String>()
        for record in records {
            let folder = CordedItemID.normalize(record.folderPath)
            guard !folder.isEmpty else { continue }
            let parts = folder.split(separator: "/").map(String.init)
            var current = ""
            for part in parts {
                current = current.isEmpty ? part : "\(current)/\(part)"
                allPaths.insert(current)
            }
        }
        return allPaths.sorted { a, b in
            let depthA = a.split(separator: "/").count
            let depthB = b.split(separator: "/").count
            if depthA != depthB { return depthA < depthB }
            return a.localizedStandardCompare(b) == .orderedAscending
        }
    }

    private func makeAnchor(from items: [FileProviderItem], deviceTag: String) -> NSFileProviderSyncAnchor {
        // Hash the FULL sorted list of (itemIdentifier, itemVersion) pairs via SHA-256 so anchors
        // stay compact (~110 bytes, well below Apple's 500-byte limit) and embed the active container
        // + device signature so device switches cleanly expire stale anchors.
        let sorted = items.sorted { $0.itemIdentifier.rawValue < $1.itemIdentifier.rawValue }
        var hasher = SHA256()
        var ids = Set<String>()
        ids.reserveCapacity(sorted.count)
        for item in sorted {
            let rawID = item.itemIdentifier.rawValue
            ids.insert(rawID)
            hasher.update(data: Data(rawID.utf8))
            hasher.update(data: Data([0x1F]))
            hasher.update(data: item.itemVersion.contentVersion)
            hasher.update(data: Data([0x1F]))
            hasher.update(data: item.itemVersion.metadataVersion)
            hasher.update(data: Data([0x0A]))
        }
        let containerTag = Self.shortHash(enumeratedItemIdentifier.rawValue)
        let digestHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let anchorString = "v8|\(containerTag)|\(deviceTag)|\(digestHex)|n=\(sorted.count)"
        // Only cache ID sets for small containers (<= pageSize) so 25K-50K libraries never bloat `.appex` RAM
        if sorted.count <= Self.pageSize {
            Self.cacheIDs(ids, forAnchor: anchorString)
        }
        return NSFileProviderSyncAnchor(Data(anchorString.utf8))
    }

    private static func cacheIDs(_ ids: Set<String>, forAnchor anchor: String) {
        anchorCacheLock.withLock {
            if anchorIDCache[anchor] == nil {
                anchorOrder.append(anchor)
                if anchorOrder.count > maxCachedAnchors {
                    let evicted = anchorOrder.removeFirst()
                    anchorIDCache.removeValue(forKey: evicted)
                }
            }
            anchorIDCache[anchor] = ids
        }
    }

    private static func cachedIDs(forAnchor anchor: String) -> Set<String>? {
        anchorCacheLock.withLock {
            anchorIDCache[anchor]
        }
    }

    private func extractImmediateChildFolders(parentPath: String, from records: [SharedMediaRecord]) -> [String] {
        let normalizedParent = CordedItemID.normalize(parentPath)
        let prefix = normalizedParent.isEmpty ? "" : normalizedParent + "/"
        var childPaths = Set<String>()

        for record in records {
            let folder = CordedItemID.normalize(record.folderPath)
            guard !folder.isEmpty else { continue }
            if normalizedParent.isEmpty {
                if let firstComp = folder.split(separator: "/").first {
                    childPaths.insert(String(firstComp))
                }
            } else if folder.hasPrefix(prefix) {
                let remainder = String(folder.dropFirst(prefix.count))
                if let nextComp = remainder.split(separator: "/").first {
                    childPaths.insert("\(normalizedParent)/\(nextComp)")
                }
            }
        }

        let priority = ["DCIM", "Pictures", "Movies", "Download", "Downloads"]
        return childPaths.sorted { a, b in
            let ia = priority.firstIndex(where: { $0.caseInsensitiveCompare(a) == .orderedSame }) ?? 99
            let ib = priority.firstIndex(where: { $0.caseInsensitiveCompare(b) == .orderedSame }) ?? 99
            if ia != ib { return ia < ib }
            return a.localizedStandardCompare(b) == .orderedAscending
        }
    }
}
