import Foundation

enum SharedDeviceKind: String, Codable, Hashable {
    case iPhone
    case android
}

enum SharedMediaKind: String, Codable, Hashable {
    case photo
    case video
}

enum SharedTransportMode: String, Codable, Hashable {
    case imageCapture
    case adbTurbo
    case mtpFallback

    var displayLabel: String {
        switch self {
        case .imageCapture: return "Apple USB (ImageCapture)"
        case .adbTurbo: return "ADB Turbo"
        case .mtpFallback: return "MTP USB"
        }
    }
}

struct SharedDeviceSummary: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let model: String
    let kind: SharedDeviceKind
    let transport: SharedTransportMode
    let itemCount: Int
}

struct SharedMediaRecord: Codable, Identifiable, Hashable {
    let id: String
    let deviceID: String
    let filename: String
    let kind: SharedMediaKind
    let fileSize: Int64
    let creationDate: Date
    let localRelativePath: String?
    /// Relative folder path on the phone (e.g. `"DCIM/Camera"`, `"Pictures/Screenshots"`, `"Download"`).
    var folderPath: String = "DCIM"
}

struct SharedCatalogSnapshot: Codable {
    let updatedAt: Date
    let destinationFolderName: String
    let devices: [SharedDeviceSummary]
    let mediaItems: [SharedMediaRecord]
    let importedItems: [SharedMediaRecord]
    var hostAppActive: Bool = false
    var adbUnauthorized: Bool = false

    static let empty = SharedCatalogSnapshot(
        updatedAt: Date(),
        destinationFolderName: "Pictures/Corded",
        devices: [],
        mediaItems: [],
        importedItems: [],
        hostAppActive: false,
        adbUnauthorized: false
    )
}

struct FinderPullRequest: Codable {
    let requestID: String
    let itemID: String
    let createdAt: Date
}

struct FinderPullResponse: Codable {
    let requestID: String
    let stagedFilename: String?
    let errorMessage: String?
}

struct FinderExtensionSettings: Codable, Equatable {
    /// When enabled, `CordedFileProvider` uses a memory-bounded standalone `ImageCaptureCore`
    /// client to browse and copy iPhone media in Finder even when `Corded.app` is quit (`Cmd+Q`).
    var standaloneIPhoneFinderEnabled: Bool = false
}

enum FinderSettingsStore {
    private static let lock = NSLock()
    private static var cachedModDate: Date?
    private static var cachedValue: FinderExtensionSettings = FinderExtensionSettings()

    static func load() -> FinderExtensionSettings {
        guard let url = SharedConstants.finderSettingsURL else {
            return FinderExtensionSettings()
        }
        let modDate = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        if let modDate,
           let hit = lock.withLock({ cachedModDate == modDate ? cachedValue : nil }) {
            return hit
        }
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(FinderExtensionSettings.self, from: data) else {
            return FinderExtensionSettings()
        }
        if let modDate {
            lock.withLock {
                cachedModDate = modDate
                cachedValue = decoded
            }
        }
        return decoded
    }

    static func save(_ settings: FinderExtensionSettings) {
        guard let url = SharedConstants.finderSettingsURL else { return }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(settings) else { return }
        try? data.write(to: url, options: .atomic)
        let modDate = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        lock.withLock {
            cachedModDate = modDate
            cachedValue = settings
        }
    }
}

enum SharedCatalogStore {
    private static let cacheLock = NSLock()
    private static var cachedModDate: Date?
    private static var cachedFileSize: Int64?
    private static var cachedSnapshot: SharedCatalogSnapshot?

    static func save(_ snapshot: SharedCatalogSnapshot) {
        guard let url = SharedConstants.catalogFileURL else { return }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(snapshot) else { return }

        let tempURL = dir.appendingPathComponent(".catalog_\(UUID().uuidString).tmp")
        do {
            try data.write(to: tempURL, options: .atomic)
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tempURL)
            } else {
                try FileManager.default.moveItem(at: tempURL, to: url)
            }
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let modDate = attrs[.modificationDate] as? Date,
               let size = (attrs[.size] as? NSNumber)?.int64Value {
                cacheLock.withLock {
                    cachedModDate = modDate
                    cachedFileSize = size
                    cachedSnapshot = snapshot
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
        }
    }

    static func load() -> SharedCatalogSnapshot {
        guard let url = SharedConstants.catalogFileURL else {
            return .empty
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let modDate = attrs?[.modificationDate] as? Date
        let size = (attrs?[.size] as? NSNumber)?.int64Value

        if let modDate, let size {
            if let hit = cacheLock.withLock({ () -> SharedCatalogSnapshot? in
                guard cachedModDate == modDate, cachedFileSize == size else { return nil }
                return cachedSnapshot
            }) {
                return hit
            }
        }

        guard let data = try? Data(contentsOf: url) else {
            cacheLock.withLock {
                cachedModDate = nil
                cachedFileSize = nil
                cachedSnapshot = nil
            }
            return .empty
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = (try? decoder.decode(SharedCatalogSnapshot.self, from: data)) ?? .empty
        if let modDate, let size {
            cacheLock.withLock {
                cachedModDate = modDate
                cachedFileSize = size
                cachedSnapshot = decoded
            }
        }
        return decoded
    }
}
