import FileProvider
import Foundation

final class FileProviderEnumerator: NSObject, NSFileProviderEnumerator {
    private let enumeratedItemIdentifier: NSFileProviderItemIdentifier
    private let client = FileProviderADBClient.shared

    init(enumeratedItemIdentifier: NSFileProviderItemIdentifier) {
        self.enumeratedItemIdentifier = enumeratedItemIdentifier
        super.init()
    }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }

            if self.enumeratedItemIdentifier == .rootContainer || self.enumeratedItemIdentifier == .workingSet {
                let items = self.currentRootItems()
                observer.didEnumerate(items)
                observer.finishEnumerating(upTo: nil)
                return
            }

            if let parsed = CordedItemID(providerIdentifier: self.enumeratedItemIdentifier),
               case let .folder(relativePath) = parsed {
                let items = self.currentChildren(ofFolder: relativePath)
                observer.didEnumerate(items)
                observer.finishEnumerating(upTo: nil)
                return
            }

            observer.finishEnumerating(upTo: nil)
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let prevRaw = String(data: anchor.rawValue, encoding: .utf8) ?? ""
            let currItems: [FileProviderItem]
            if self.enumeratedItemIdentifier == .rootContainer || self.enumeratedItemIdentifier == .workingSet {
                currItems = self.currentRootItems()
            } else if let parsed = CordedItemID(providerIdentifier: self.enumeratedItemIdentifier),
                      case let .folder(relativePath) = parsed {
                currItems = self.currentChildren(ofFolder: relativePath)
            } else {
                currItems = []
            }

            let newAnchor = self.makeAnchor(from: currItems)
            let newRaw = String(data: newAnchor.rawValue, encoding: .utf8) ?? ""

            guard prevRaw != newRaw else {
                observer.finishEnumeratingChanges(upTo: newAnchor, moreComing: false)
                return
            }

            // Explicitly delete any items that were in the previous anchor but are no longer present
            // (e.g., removing `Connect phone & enable ADB Turbo.txt` the instant real folders appear!)
            let prevIDs = Set(Self.decodeAnchorIDs(prevRaw))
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
            let items: [FileProviderItem]
            if self.enumeratedItemIdentifier == .rootContainer || self.enumeratedItemIdentifier == .workingSet {
                items = self.currentRootItems()
            } else if let parsed = CordedItemID(providerIdentifier: self.enumeratedItemIdentifier),
                      case let .folder(relativePath) = parsed {
                items = self.currentChildren(ofFolder: relativePath)
            } else {
                items = []
            }
            completionHandler(self.makeAnchor(from: items))
        }
    }

    // MARK: - Unified Resolution (Bridge First -> Direct ADB Fallback)

    private func currentRootItems() -> [FileProviderItem] {
        let snapshot = SharedCatalogStore.load()

        // Path A: Corded.app is active — use live synced catalog & yield USB ADB cleanly
        if SharedConstants.isHostAppActiveMarkerPresent {
            client.yieldUSBToHostApp()
            if !snapshot.mediaItems.isEmpty {
                let topFolders = extractImmediateChildFolders(parentPath: "", from: snapshot.mediaItems)
                return topFolders.map { FileProviderItem(folderRelativePath: $0) }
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

    private func currentChildren(ofFolder relativePath: String) -> [FileProviderItem] {
        let norm = CordedItemID.normalize(relativePath)
        let snapshot = SharedCatalogStore.load()

        if SharedConstants.isHostAppActiveMarkerPresent {
            client.yieldUSBToHostApp()
            let subFolders = extractImmediateChildFolders(parentPath: norm, from: snapshot.mediaItems)
            let directFiles = snapshot.mediaItems.filter {
                CordedItemID.normalize($0.folderPath) == norm
            }
            var items = subFolders.map { FileProviderItem(folderRelativePath: $0) }
            items.append(contentsOf: directFiles.map { FileProviderItem(bridgeMediaRecord: $0) })
            return items
        }

        if case let .authorized(serial, _) = client.detectStatus() {
            let remoteDir = CordedItemID.remoteADBPath(for: norm)
            let entries = client.listDirectory(serial: serial, remoteDirectory: remoteDir)
            return entries.map { FileProviderItem(remoteEntry: $0) }
        }

        return []
    }

    private func makeAnchor(from items: [FileProviderItem]) -> NSFileProviderSyncAnchor {
        // Encode sorted item identifiers so `enumerateChanges` knows the exact delta
        let ids = items.map { $0.itemIdentifier.rawValue }.sorted()
        let joined = "v6|" + ids.prefix(64).joined(separator: ",") + "|n=\(ids.count)"
        return NSFileProviderSyncAnchor(Data(joined.utf8))
    }

    private static func decodeAnchorIDs(_ raw: String) -> [String] {
        let parts = raw.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts[0] == "v6" else { return [] }
        return parts[1].split(separator: ",").map(String.init)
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
