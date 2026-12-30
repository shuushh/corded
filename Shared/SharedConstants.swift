import Darwin
import Foundation

enum SharedConstants {
    static let appGroupIdentifier = "group.com.corded.app"
    static let fileProviderDomainIdentifier = "com.corded.fileprovider.v8"
    static let legacyFileProviderDomainIdentifiers = [
        "com.corded.fileprovider.usb",
        "com.corded.fileprovider.v4",
        "com.corded.fileprovider.v6",
        "com.corded.fileprovider.v7"
    ]
    static let fileProviderDomainDisplayName = "Corded"
    static let catalogFilename = "catalog_snapshot.json"
    static let importedMirrorFolderName = "CopiedMirror"

    static let releasesURL = URL(string: "https://github.com/shuushh/corded/releases/latest")!

    /// App version read from Info.plist (`CFBundleShortVersionString`, e.g. `1.0`, `1.01`, `1.02`, `2.0`).
    static var appVersionString: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.02"
    }

    static var formattedVersion: String {
        "v\(appVersionString)"
    }

    /// Resolves the user's real macOS home directory (e.g. `/Users/<name>`) rather than the
    /// hidden sandbox container (`~/Library/Containers/.../Data`), so default transfers land in
    /// `~/Pictures/Corded` (entitled via `com.apple.security.assets.pictures.read-write`).
    static var realUserHomeURL: URL {
        if let pw = getpwuid(getuid()), let homeCStr = pw.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: homeCStr), isDirectory: true)
        }
        let path = FileManager.default.homeDirectoryForCurrentUser.path
        if let range = path.range(of: "/Library/Containers/") {
            return URL(fileURLWithPath: String(path[..<range.lowerBound]), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    static var defaultDestinationURL: URL {
        realUserHomeURL
            .appendingPathComponent("Pictures", isDirectory: true)
            .appendingPathComponent("Corded", isDirectory: true)
    }

    static func abbreviatedDisplayPath(for url: URL) -> String {
        let homePath = realUserHomeURL.path
        let fullPath = url.path
        if fullPath.lowercased().hasPrefix(homePath.lowercased()) {
            return "~" + fullPath.dropFirst(homePath.count)
        }
        return fullPath
    }

    /// Resolves a verified writable shared directory accessible by BOTH `Corded.app` and `CordedFileProvider.appex`.
    /// Uses the App Group container when provisioned/writable; under ad-hoc local signing (where macOS
    /// blocks writes inside `~/Library/Group Containers/group.*`), uses the hidden
    /// `~/Pictures/.corded_bridge` folder (outside `~/Pictures/Corded`, so deleting copied media folders
    /// never wipes the live IPC bridge or Android USB Debugging RSA keypair).
    static let sharedContainerURL: URL? = {
        let fm = FileManager.default
        if let groupURL = fm.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) {
            let groupDir = groupURL.appendingPathComponent("Library/Application Support/Corded", isDirectory: true)
            if ensureDirectoryWritable(groupDir) {
                return groupDir
            }
        }

        let picturesBridge = realUserHomeURL
            .appendingPathComponent("Pictures", isDirectory: true)
            .appendingPathComponent(".corded_bridge", isDirectory: true)
        if ensureDirectoryWritable(picturesBridge) {
            migrateLegacyBridgeADBKeyIfNeeded(into: picturesBridge)
            return picturesBridge
        }

        let fallback = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("CordedShared", isDirectory: true)
        if let fallback {
            _ = ensureDirectoryWritable(fallback)
        }
        return fallback
    }()

    /// One-time migration of the shared Android RSA `adbkey` from the legacy
    /// `~/Pictures/Corded/.corded_bridge/adb-home` location so users do not need to re-approve USB Debugging.
    private static func migrateLegacyBridgeADBKeyIfNeeded(into newBridge: URL) {
        let fm = FileManager.default
        let legacyBridge = defaultDestinationURL.appendingPathComponent(".corded_bridge", isDirectory: true)
        let legacyADBHome = legacyBridge.appendingPathComponent("adb-home", isDirectory: true)
        let newADBHome = newBridge.appendingPathComponent("adb-home", isDirectory: true)

        guard fm.fileExists(atPath: legacyADBHome.path) else { return }
        if !fm.fileExists(atPath: newADBHome.appendingPathComponent("adbkey").path) {
            try? fm.createDirectory(at: newADBHome, withIntermediateDirectories: true)
            if let files = try? fm.contentsOfDirectory(at: legacyADBHome, includingPropertiesForKeys: nil) {
                for src in files {
                    let dst = newADBHome.appendingPathComponent(src.lastPathComponent, isDirectory: false)
                    if !fm.fileExists(atPath: dst.path) {
                        try? fm.copyItem(at: src, to: dst)
                    }
                }
            }
        }
    }

    private static func ensureDirectoryWritable(_ dir: URL) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let probe = dir.appendingPathComponent(".write_probe_\(getpid())", isDirectory: false)
            try Data("ok".utf8).write(to: probe, options: .atomic)
            try? fm.removeItem(at: probe)
            return true
        } catch {
            return false
        }
    }

    static var catalogFileURL: URL? {
        sharedContainerURL?.appendingPathComponent(catalogFilename, isDirectory: false)
    }

    /// Returns the legacy `CopiedMirror` directory URL ONLY if it already exists on disk (never recreates it).
    static var existingLegacyMirrorDirectoryURL: URL? {
        guard let base = sharedContainerURL else { return nil }
        let dir = base.appendingPathComponent(importedMirrorFolderName, isDirectory: true)
        return FileManager.default.fileExists(atPath: dir.path) ? dir : nil
    }

    /// Shared directory for `adbkey` / `adbkey.pub` so both Corded.app and CordedFileProvider
    /// share one RSA keypair (approve USB Debugging once on the phone).
    static var sharedADBHomeURL: URL? {
        guard let base = sharedContainerURL else { return nil }
        let dir = base.appendingPathComponent("adb-home", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var finderRequestsDirectoryURL: URL? {
        guard let base = sharedContainerURL else { return nil }
        let dir = base.appendingPathComponent("FinderRequests", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var finderResponsesDirectoryURL: URL? {
        guard let base = sharedContainerURL else { return nil }
        let dir = base.appendingPathComponent("FinderResponses", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var finderStagingDirectoryURL: URL? {
        guard let base = sharedContainerURL else { return nil }
        let dir = base.appendingPathComponent("FinderStaging", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Lightweight marker file indicating `Corded.app` is currently running and owns the USB session.
    static var hostAppActiveMarkerURL: URL? {
        sharedContainerURL?.appendingPathComponent("host_active.marker", isDirectory: false)
    }

    static func setHostAppActiveMarker(_ active: Bool) {
        guard let url = hostAppActiveMarkerURL else { return }
        if active {
            try? Data("\(getpid())".utf8).write(to: url, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// True only while `Corded.app` is actively running (marker exists and was refreshed within the last 15s).
    /// Prevents a crash or force-quit from leaving Finder permanently waiting on a dead host bridge.
    static var isHostAppActiveMarkerPresent: Bool {
        guard let url = hostAppActiveMarkerURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modDate = attrs[.modificationDate] as? Date else {
            return false
        }
        return Date().timeIntervalSince(modDate) < 15.0
    }

    /// Marker indicating `CordedFileProvider`'s standalone `fp-adb` daemon currently owns USB ADB.
    /// Allows `Corded.app` on launch to wait cleanly until `fp-adb` finishes yielding USB.
    static var fpADBActiveMarkerURL: URL? {
        sharedContainerURL?.appendingPathComponent("fp_adb_active.marker", isDirectory: false)
    }

    static func setFPADBActiveMarker(_ active: Bool) {
        guard let url = fpADBActiveMarkerURL else { return }
        if active {
            try? Data("\(getpid())".utf8).write(to: url, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    static var isFPADBActiveMarkerPresent: Bool {
        guard let url = fpADBActiveMarkerURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modDate = attrs[.modificationDate] as? Date else {
            return false
        }
        return Date().timeIntervalSince(modDate) < 60.0
    }

    /// Finder File Provider storage-protection limits shared by the extension and Settings UI.
    enum FinderCachePolicy {
        /// Maximum single file size (500 MB) allowed to materialize inside Finder's File Provider cache.
        /// Larger 4K/8K videos should be copied directly using the Corded app (zero hidden cache duplication).
        static let maxSingleFileBytes: Int64 = 500 * 1024 * 1024
        static let maxSingleFileDisplay: String = "500 MB"

        /// Bulk-download burst guard window (prevents accidentally downloading 120+ GB folders like `Camera`).
        static let burstWindowSeconds: TimeInterval = 60.0
        static let maxFilesPerBurstWindow: Int = 12
        static let maxBytesPerBurstWindow: Int64 = 750 * 1024 * 1024
        static let maxConcurrentFetches: Int = 4
        static let bulkCooldownSeconds: TimeInterval = 15.0

        /// Automatic eviction policy: evict materialized items from Finder's hidden cache shortly after viewing/copying.
        static let autoEvictDelaySeconds: TimeInterval = 30.0
        static let maxSoftCachedItems: Int = 6
        static let maxSoftCachedBytes: Int64 = 200 * 1024 * 1024

        /// Memory-safe limits for optional standalone iPhone Finder browsing when Corded.app is closed.
        /// Caps the in-extension catalog at the newest 25,000 items and auto-frees RAM after 45s idle.
        static let maxStandaloneIPhoneItems: Int = 25_000
        static let standaloneIPhoneIdleSeconds: TimeInterval = 45.0
    }

    static var finderSettingsURL: URL? {
        sharedContainerURL?.appendingPathComponent("finder_settings.json", isDirectory: false)
    }

    static var finderGuardNoticeURL: URL? {
        sharedContainerURL?.appendingPathComponent("finder_guard_notice.json", isDirectory: false)
    }

    static func postFinderGuardNotice(_ message: String) {
        guard let url = finderGuardNoticeURL else { return }
        let payload: [String: Any] = [
            "message": message,
            "timestamp": Date().timeIntervalSince1970
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload) {
            try? data.write(to: url, options: .atomic)
        }
    }

    static func consumeFinderGuardNotice() -> String? {
        guard let url = finderGuardNoticeURL,
              let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = json["message"] as? String else {
            return nil
        }
        try? FileManager.default.removeItem(at: url)
        return message
    }

    /// Process-local UNIX domain socket path strictly inside the sandbox `$TMPDIR`.
    static func localADBSocketPath(suffix: String) -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("corded-\(suffix).sock", isDirectory: false).path
    }
}
