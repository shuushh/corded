import FileProvider
import Foundation
import UniformTypeIdentifiers

enum CordedStatusNoteKind: String, Equatable, CaseIterable {
    case disconnected = "status-disconnected"
    case adbUnauthorized = "status-unauthorized"
    case iPhoneOpenApp = "status-iphone-open-app"
    case iPhoneLocked = "status-iphone-locked"
    case iPhoneLoading = "status-iphone-loading"
    case iPhoneTruncated = "status-iphone-truncated"
}

/// Single canonical identifier scheme shared across BOTH the Corded.app bridge, direct ADB,
/// and standalone iPhone ImageCaptureCore, preventing duplicate folders in Finder.
enum CordedItemID: Equatable {
    case root
    case statusNote(CordedStatusNoteKind)
    /// Relative path under phone storage root (e.g. `"DCIM"`, `"DCIM/Camera"`, or `"Media"`).
    case folder(relativePath: String)
    /// Relative path under phone storage root (e.g. `"DCIM/Camera/PXL_20260505.jpg"` or `"Media/IMG_1234.HEIC"`).
    case file(relativePath: String)

    static let disconnectedRawID = CordedStatusNoteKind.disconnected.rawValue
    static let unauthorizedRawID = CordedStatusNoteKind.adbUnauthorized.rawValue
    static let allStatusNoteRawIDs: Set<String> = Set(CordedStatusNoteKind.allCases.map(\.rawValue))

    var providerIdentifier: NSFileProviderItemIdentifier {
        switch self {
        case .root:
            return .rootContainer
        case .statusNote(let kind):
            return NSFileProviderItemIdentifier(kind.rawValue)
        case .folder(let relativePath):
            return NSFileProviderItemIdentifier("dir:\(Self.encode(Self.normalize(relativePath)))")
        case .file(let relativePath):
            return NSFileProviderItemIdentifier("file:\(Self.encode(Self.normalize(relativePath)))")
        }
    }

    init?(providerIdentifier: NSFileProviderItemIdentifier) {
        if providerIdentifier == .rootContainer {
            self = .root
            return
        }
        let raw = providerIdentifier.rawValue
        if let noteKind = CordedStatusNoteKind(rawValue: raw) {
            self = .statusNote(noteKind)
            return
        }
        if raw.hasPrefix("dir:") {
            let encoded = String(raw.dropFirst("dir:".count))
            guard let path = Self.decode(encoded) else { return nil }
            self = .folder(relativePath: Self.normalize(path))
            return
        }
        if raw.hasPrefix("file:") {
            let encoded = String(raw.dropFirst("file:".count))
            guard let path = Self.decode(encoded) else { return nil }
            self = .file(relativePath: Self.normalize(path))
            return
        }
        return nil
    }

    static func normalize(_ path: String) -> String {
        var p = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if p.hasPrefix("sdcard/") {
            p = String(p.dropFirst("sdcard/".count))
        } else if p == "sdcard" {
            p = ""
        } else if p.hasPrefix("storage/emulated/0/") {
            p = String(p.dropFirst("storage/emulated/0/".count))
        }
        return p
    }

    static func remoteADBPath(for relativePath: String) -> String {
        let norm = normalize(relativePath)
        if norm.isEmpty {
            return "/sdcard"
        }
        if norm.hasPrefix("storage/") {
            return "/\(norm)"
        }
        return "/sdcard/\(norm)"
    }

    private static func encode(_ value: String) -> String {
        Data(value.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func decode(_ encoded: String) -> String? {
        var b64 = encoded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem > 0 {
            b64 += String(repeating: "=", count: 4 - rem)
        }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

enum FileProviderStatusContent {
    static func filename(for kind: CordedStatusNoteKind) -> String {
        switch kind {
        case .adbUnauthorized:
            return "Tap Allow USB Debugging on Phone.txt"
        case .disconnected:
            return "Connect phone & enable ADB Turbo.txt"
        case .iPhoneOpenApp:
            return "Open Corded App to Browse iPhone.txt"
        case .iPhoneLocked:
            return "Unlock iPhone & Tap Trust.txt"
        case .iPhoneLoading:
            return "Loading iPhone Library….txt"
        case .iPhoneTruncated:
            return "Open Corded for Full iPhone Library.txt"
        }
    }

    static func bodyText(for kind: CordedStatusNoteKind, totalDeviceCount: Int = 0) -> String {
        switch kind {
        case .adbUnauthorized:
            return """
            Corded — Waiting for USB Debugging Approval
            ===========================================

            Your Android phone is connected over USB with USB Debugging enabled,
            but it is waiting for your approval.

            1. Unlock your phone screen.
            2. Tap "Allow" on the "Allow USB debugging?" prompt.
            3. Finder will automatically reload your phone's folders (DCIM, Pictures, Movies, Download).

            All browsing and copying through Corded is strictly read-only and 100% offline.
            Originals always stay safely untouched on your phone.
            """
        case .disconnected:
            return """
            Corded — Live USB Finder Explorer
            =================================

            No authorized phone is currently connected.

            To browse your phone's folders directly in Finder:
            1. Connect your iPhone or Android to your Mac with a USB cable.
            2. Open the Corded app (or enable USB Debugging on Android / Background iPhone Finder in Corded Settings).
            3. Finder will automatically reload with your phone's live folders and files.

            All transfers are strictly offline and read-only—originals stay untouched on your phone.
            """
        case .iPhoneOpenApp:
            return """
            Corded — iPhone Detected Over USB
            =================================

            Your iPhone is connected, and the Corded app is currently closed.

            To browse and copy your iPhone photos/videos in Finder:
            • Open the Corded app (recommended for instant browsing and full libraries), OR
            • Enable "Browse iPhone in Finder when Corded is closed" in Corded → Settings.

            All transfers are strictly offline and read-only—originals stay untouched on your iPhone.
            """
        case .iPhoneLocked:
            return """
            Corded — Unlock Your iPhone
            ===========================

            Your iPhone is connected over USB, but it is locked or waiting for Trust approval.

            1. Unlock your iPhone screen.
            2. Tap "Trust This Computer" if prompted.
            3. Close and reopen the Corded folder in Finder (or open the Corded app).

            All transfers are strictly offline and read-only—originals stay untouched on your iPhone.
            """
        case .iPhoneLoading:
            return """
            Corded — Loading iPhone Photo Library
            =====================================

            Your iPhone is unlocked and macOS is currently reading its USB photo catalog.
            For large libraries (10,000+ photos), initial USB enumeration can take 10–20 seconds.

            Finder will refresh automatically as soon as your Media folder is ready.
            """
        case .iPhoneTruncated:
            let cap = SharedConstants.FinderCachePolicy.maxStandaloneIPhoneItems
            let totalLine = totalDeviceCount > cap
                ? "Your iPhone has \(totalDeviceCount) items; Finder is showing the newest \(cap) items to protect Mac memory while Corded is closed."
                : "Finder is showing the newest \(cap) items to protect Mac memory while Corded is closed."
            return """
            Corded — Standalone Finder Memory Protection
            ============================================

            \(totalLine)

            Open the Corded app to browse and copy your complete iPhone photo & video library
            with zero memory cap.
            """
        }
    }
}

final class FileProviderItem: NSObject, NSFileProviderItem {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let contentType: UTType
    let documentSize: NSNumber?
    let creationDate: Date?
    let contentModificationDate: Date?
    let itemVersion: NSFileProviderItemVersion
    let capabilities: NSFileProviderItemCapabilities
    let fileSystemFlags: NSFileProviderFileSystemFlags

    /// Always report items as uploaded/clean so `NSFileProviderManager.evictItem` can reclaim
    /// materialized cache storage at any time once Finder/Quick Look closes the file handle.
    var isUploaded: Bool { true }

    /// Strictly lazy on-demand materialization with automatic eviction eligibility (never eagerly cached).
    var contentPolicy: NSFileProviderContentPolicy { .downloadLazilyAndEvictOnRemoteUpdate }

    private static let stableVirtualDate = Date(timeIntervalSince1970: 1_700_000_000)

    /// Root domain container
    init(rootVersionTag: String = "root-v8") {
        self.itemIdentifier = .rootContainer
        self.parentItemIdentifier = .rootContainer
        self.filename = SharedConstants.fileProviderDomainDisplayName
        self.contentType = .folder
        self.documentSize = nil
        self.creationDate = Self.stableVirtualDate
        self.contentModificationDate = Self.stableVirtualDate
        self.capabilities = [.allowsReading, .allowsContentEnumerating]
        self.fileSystemFlags = [.userReadable, .userExecutable]
        self.itemVersion = NSFileProviderItemVersion(
            contentVersion: Data(rootVersionTag.utf8),
            metadataVersion: Data(rootVersionTag.utf8)
        )
        super.init()
    }

    /// Graceful empty-state or info `.txt` status item
    init(statusNote kind: CordedStatusNoteKind, totalDeviceCount: Int = 0) {
        let textData = Data(FileProviderStatusContent.bodyText(for: kind, totalDeviceCount: totalDeviceCount).utf8)
        self.itemIdentifier = CordedItemID.statusNote(kind).providerIdentifier
        self.parentItemIdentifier = .rootContainer
        self.filename = FileProviderStatusContent.filename(for: kind)
        self.contentType = .plainText
        self.documentSize = NSNumber(value: textData.count)
        self.creationDate = Self.stableVirtualDate
        self.contentModificationDate = Self.stableVirtualDate
        self.capabilities = [.allowsReading]
        self.fileSystemFlags = [.userReadable, .userWritable]
        let verTag = "\(kind.rawValue)-v8-\(totalDeviceCount)"
        self.itemVersion = NSFileProviderItemVersion(
            contentVersion: Data(verTag.utf8),
            metadataVersion: Data(verTag.utf8)
        )
        super.init()
    }

    /// Unified folder item (works identically for bridge AND direct ADB)
    init(
        folderRelativePath relativePath: String,
        modificationDate: Date? = nil,
        versionTag: String? = nil
    ) {
        let norm = CordedItemID.normalize(relativePath)
        self.itemIdentifier = CordedItemID.folder(relativePath: norm).providerIdentifier
        let parent = (norm as NSString).deletingLastPathComponent
        if parent.isEmpty || parent == "." || parent == "/" {
            self.parentItemIdentifier = .rootContainer
        } else {
            self.parentItemIdentifier = CordedItemID.folder(relativePath: parent).providerIdentifier
        }
        let leaf = (norm as NSString).lastPathComponent
        self.filename = SafeFileTransfer.sanitizeFilename(leaf.isEmpty ? "DCIM" : leaf)
        self.contentType = .folder
        self.documentSize = nil
        let resolvedDate = modificationDate ?? Date(timeIntervalSince1970: 0)
        self.creationDate = resolvedDate
        self.contentModificationDate = resolvedDate
        self.capabilities = [.allowsReading, .allowsContentEnumerating]
        self.fileSystemFlags = [.userReadable, .userExecutable]
        let verSuffix: String
        if let versionTag, !versionTag.isEmpty {
            verSuffix = versionTag
        } else if let modificationDate {
            verSuffix = "m\(Int(modificationDate.timeIntervalSince1970))"
        } else {
            verSuffix = "static"
        }
        let ver = "dir-v7-\(norm)-\(verSuffix)"
        self.itemVersion = NSFileProviderItemVersion(
            contentVersion: Data(ver.utf8),
            metadataVersion: Data(ver.utf8)
        )
        super.init()
    }

    /// Unified file item (works identically for bridge AND direct ADB)
    init(fileRelativePath relativePath: String, filename: String, fileSize: Int64, modificationDate: Date) {
        let norm = CordedItemID.normalize(relativePath)
        self.itemIdentifier = CordedItemID.file(relativePath: norm).providerIdentifier
        let parent = (norm as NSString).deletingLastPathComponent
        if parent.isEmpty || parent == "." || parent == "/" {
            self.parentItemIdentifier = .rootContainer
        } else {
            self.parentItemIdentifier = CordedItemID.folder(relativePath: parent).providerIdentifier
        }
        self.filename = SafeFileTransfer.sanitizeFilename(filename)
        self.contentType = Self.utType(forFilename: filename)
        self.documentSize = NSNumber(value: fileSize)
        self.creationDate = modificationDate
        self.contentModificationDate = modificationDate
        // Keep files unlocked (`userWritable` + `.allowsWriting`) so copies dragged out to
        // ~/Downloads or Desktop are normal unlocked Mac files (no BSD `uchg` Locked flag),
        // while `modifyItem` acknowledges benign read-side xattr touches and rejects actual edits.
        self.capabilities = [.allowsReading, .allowsWriting]
        self.fileSystemFlags = [.userReadable, .userWritable]
        let ver = "v7-\(fileSize)-\(Int(modificationDate.timeIntervalSince1970))"
        self.itemVersion = NSFileProviderItemVersion(
            contentVersion: Data(ver.utf8),
            metadataVersion: Data(ver.utf8)
        )
        super.init()
    }

    convenience init(remoteEntry entry: ADBRemoteEntry) {
        let norm = CordedItemID.normalize(entry.remotePath)
        if entry.isDirectory {
            self.init(folderRelativePath: norm, modificationDate: entry.modificationDate)
        } else {
            self.init(
                fileRelativePath: norm,
                filename: entry.name,
                fileSize: entry.fileSize,
                modificationDate: entry.modificationDate
            )
        }
    }

    convenience init(bridgeMediaRecord record: SharedMediaRecord) {
        let folder = CordedItemID.normalize(record.folderPath)
        let safeName = SafeFileTransfer.sanitizeFilename(record.filename)
        let relPath = folder.isEmpty ? safeName : "\(folder)/\(safeName)"
        self.init(
            fileRelativePath: relPath,
            filename: safeName,
            fileSize: record.fileSize,
            modificationDate: record.creationDate
        )
    }

    convenience init(standaloneIPhoneEntry entry: StandaloneIPhoneEntry) {
        self.init(
            fileRelativePath: "Media/\(entry.safeFilename)",
            filename: entry.safeFilename,
            fileSize: entry.fileSize,
            modificationDate: entry.creationDate
        )
    }

    private static func utType(forFilename filename: String) -> UTType {
        let ext = (filename as NSString).pathExtension.lowercased()
        if !ext.isEmpty, let specific = UTType(filenameExtension: ext) {
            return specific
        }
        return .data
    }
}
