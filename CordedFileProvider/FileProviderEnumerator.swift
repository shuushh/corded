import CryptoKit
import FileProvider
import Foundation

final class FileProviderEnumerator: NSObject, NSFileProviderEnumerator {
    private let enumeratedItemIdentifier: NSFileProviderItemIdentifier
    private let client = FileProviderADBClient.shared

    /// Bounded in-memory cache mapping compact SHA-256 sync anchors to their full item ID sets
    /// so `enumerateChanges` computes exact deletions even for folders with thousands of files.
    private static let anchorCacheLock = NSLock()
    private static var anchorIDCache: [String: Set<String>] = [:]
    private static var anchorOrder: [String] = []
    private static let maxCachedAnchors = 64

    init(enumeratedItemIdentifier: NSFileProviderItemIdentifier) {
        self.enumeratedItemIdentifier = enumeratedItemIdentifier
        super.init()
    }

    func invalidate() {}

    private static let pageSize = 500

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }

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
            guard let self else { return }
            let prevRaw = String(data: anchor.rawValue, encoding: .utf8) ?? ""
            let currItems: [FileProviderItem]
            do {
                currItems = try self.resolveItemsForCurrentContainer()
            } catch {
                observer.finishEnumeratingWithError(error)
                return
            }

            let newAnchor = self.makeAnchor(from: currItems)
            let newRaw = String(data: newAnchor.rawValue, encoding: .utf8) ?? ""

            guard prevRaw != newRaw else {
                observer.finishEnumeratingChanges(upTo: newAnchor, moreComing: false)
                return
            }

            // Look up the exact full previous ID set for `prevRaw`. If the anchor predates this
            // extension process (or is a legacy truncated `v6|` anchor), or if the delta is very large,
            // expire the anchor so `fileproviderd` performs a clean paginated full re-enumeration.
            guard let prevIDs = Self.cachedIDs(forAnchor: prevRaw),
                  currItems.count <= Self.pageSize else {
                observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
                return
            }

            let currIDs = Set(currItems.map { $0.itemIdentifier.rawValue })
            var deleted = prevIDs.subtracting(currIDs).map { NSFileProviderItemIdentifier($0) }

            // Always ensure stale status notes are deleted when real phone folders are active
            if !currIDs.contains(CordedItemID.disconnectedRawID) {
                deleted.append(CordedItemID.statusNote(isUnauthorized: false).providerIdentifier)
            }
            if !currIDs.contains(CordedItemID.unauthorizedRawID) {
                deleted.append(CordedItemID.statusNote(isUnauthorized: true).providerIdentifier)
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
            guard let items = try? self.resolveItemsForCurrentContainer() else {
                completionHandler(nil)
                return
            }
            completionHandler(self.makeAnchor(from: items))
        }
    }

    private func resolveItemsForCurrentContainer() throws -> [FileProviderItem] {
        if enumeratedItemIdentifier == .rootContainer {
            return currentRootItems()
        }
        if enumeratedItemIdentifier == .workingSet {
            return currentWorkingSetItems()
        }
        if let parsed = CordedItemID(providerIdentifier: enumeratedItemIdentifier),
           case let .folder(relativePath) = parsed {
            return try currentChildren(ofFolder: relativePath)
        }
        return []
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

    private func currentRootItems() -> [FileProviderItem] {
        let snapshot = SharedCatalogStore.load()

        // Path A: Corded.app is active — use live synced catalog & yield USB ADB cleanly
        if SharedConstants.isHostAppActiveMarkerPresent {
            client.yieldUSBToHostApp()
            if !snapshot.mediaItems.isEmpty {
                let topFolders = extractImmediateChildFolders(parentPath: "", from: snapshot.mediaItems)
                return topFolders.map { folderPath in
                    let stats = Self.folderVersionStats(for: folderPath, in: snapshot.mediaItems)
                    return FileProviderItem(
                        folderRelativePath: folderPath,
                        modificationDate: stats.latestDate,
                        versionTag: stats.versionTag
                    )
                }
            }
            return [FileProviderItem(statusNoteIsUnauthorized: snapshot.adbUnauthorized)]
        }

        // Path B: Corded.app is closed — enumerate directly via standalone ADB
        switch client.detectStatus() {
        case .authorized(let serial, _):
            let folders = client.listRootFolders(serial: serial)
            if !folders.isEmpty {
                return folders.map { FileProviderItem(remoteEntry: $0) }
            }
            return [FileProviderItem(statusNoteIsUnauthorized: false)]
        case .unauthorized:
            return [FileProviderItem(statusNoteIsUnauthorized: true)]
        case .disconnected:
            return [FileProviderItem(statusNoteIsUnauthorized: false)]
        }
    }

    /// Working-set enumeration used by `fileproviderd` to track domain-wide changes.
    /// In Path A (host app active), includes all discovered folders (with deterministic child-count/date
    /// versions) and files so nested folders like `DCIM/DJI Album` update immediately in Finder.
    /// In Path B (standalone ADB), reports root folders with live phone mtimes without recursive USB walks.
    private func currentWorkingSetItems() -> [FileProviderItem] {
        let snapshot = SharedCatalogStore.load()

        if SharedConstants.isHostAppActiveMarkerPresent {
            client.yieldUSBToHostApp()
            guard !snapshot.mediaItems.isEmpty else {
                return [FileProviderItem(statusNoteIsUnauthorized: snapshot.adbUnauthorized)]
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
    ) -> (latestDate: Date?, versionTag: String) {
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
        return (latestDate, "c\(count)-t\(ts)")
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

    private func makeAnchor(from items: [FileProviderItem]) -> NSFileProviderSyncAnchor {
        // Hash the FULL sorted list of (itemIdentifier, itemVersion) pairs via SHA-256 so anchors
        // stay compact (<100 bytes, well below Apple's 500-byte limit) and never truncate >64 items.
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
        let digestHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let anchorString = "v7|\(digestHex)|n=\(sorted.count)"
        Self.cacheIDs(ids, forAnchor: anchorString)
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
