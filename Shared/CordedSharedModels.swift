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
    private static var cachedFileSize: Int64?
    private static var cachedInode: UInt64?
    private static var cachedValue: FinderExtensionSettings = FinderExtensionSettings()

    static func load() -> FinderExtensionSettings {
        guard let url = SharedConstants.finderSettingsURL else {
            return FinderExtensionSettings()
        }
        return lock.withLock {
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let modDate = attrs?[.modificationDate] as? Date
            let size = (attrs?[.size] as? NSNumber)?.int64Value
            let inode = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value
            if let modDate,
               cachedModDate == modDate,
               cachedFileSize == size,
               cachedInode == inode {
                return cachedValue
            }
            guard let data = try? Data(contentsOf: url),
                  let decoded = try? JSONDecoder().decode(FinderExtensionSettings.self, from: data) else {
                return FinderExtensionSettings()
            }
            cachedModDate = modDate
            cachedFileSize = size
            cachedInode = inode
            cachedValue = decoded
            return decoded
        }
    }

    static func save(_ settings: FinderExtensionSettings) {
        guard let url = SharedConstants.finderSettingsURL else { return }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(settings) else { return }
        try? data.write(to: url, options: .atomic)
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let modDate = attrs?[.modificationDate] as? Date
        let size = (attrs?[.size] as? NSNumber)?.int64Value
        let inode = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value
        lock.withLock {
            cachedModDate = modDate
            cachedFileSize = size
            cachedInode = inode
            cachedValue = settings
        }
    }
}

struct SharedFolderStats {
    let count: Int
    let latestDate: Date?
    let versionTag: String
}

enum SharedCatalogStore {
    private static let cacheLock = NSLock()
    private static let loadLock = NSLock()
    private static var cachedModDate: Date?
    private static var cachedFileSize: Int64?
    private static var cachedInode: UInt64?
    private static var cachedSnapshot: SharedCatalogSnapshot?
    private static var cachedPathIndex: [String: SharedMediaRecord]?
    private static var cachedFolderStats: [String: SharedFolderStats]?

    static func clearMemoryCache() {
        cacheLock.withLock {
            cachedModDate = nil
            cachedFileSize = nil
            cachedInode = nil
            cachedSnapshot = nil
            cachedPathIndex = nil
            cachedFolderStats = nil
        }
    }

    static func normalizeFolderPath(_ raw: String) -> String {
        var norm = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if norm.hasPrefix("sdcard/") {
            norm = String(norm.dropFirst("sdcard/".count))
        } else if norm == "sdcard" {
            norm = ""
        } else if norm.hasPrefix("storage/emulated/0/") {
            norm = String(norm.dropFirst("storage/emulated/0/".count))
        }
        return norm
    }

    private static func buildPathIndex(for snapshot: SharedCatalogSnapshot) -> [String: SharedMediaRecord] {
        var index: [String: SharedMediaRecord] = [:]
        index.reserveCapacity(snapshot.mediaItems.count)
        for rec in snapshot.mediaItems {
            let folder = normalizeFolderPath(rec.folderPath)
            let safeName = SafeFileTransfer.sanitizeFilename(rec.filename)
            let key = folder.isEmpty ? safeName : "\(folder)/\(safeName)"
            if index[key] == nil {
                index[key] = rec
            }
        }
        return index
    }

    private static func buildFolderStats(for snapshot: SharedCatalogSnapshot) -> [String: SharedFolderStats] {
        var counts: [String: Int] = [:]
        var latestDates: [String: Date] = [:]
        for rec in snapshot.mediaItems {
            let folder = normalizeFolderPath(rec.folderPath)
            // Always update root ("") and every ancestor folder path in a single O(N) pass
            counts["", default: 0] += 1
            if let existing = latestDates[""] {
                if rec.creationDate > existing { latestDates[""] = rec.creationDate }
            } else {
                latestDates[""] = rec.creationDate
            }

            guard !folder.isEmpty else { continue }
            var current = ""
            for part in folder.split(separator: "/") {
                current = current.isEmpty ? String(part) : "\(current)/\(part)"
                counts[current, default: 0] += 1
                if let existing = latestDates[current] {
                    if rec.creationDate > existing { latestDates[current] = rec.creationDate }
                } else {
                    latestDates[current] = rec.creationDate
                }
            }
        }

        var result: [String: SharedFolderStats] = [:]
        result.reserveCapacity(counts.count)
        for (path, count) in counts {
            let latest = latestDates[path]
            let ts = Int(latest?.timeIntervalSince1970 ?? 0)
            result[path] = SharedFolderStats(count: count, latestDate: latest, versionTag: "c\(count)-t\(ts)")
        }
        return result
    }

    /// O(1) cached folder stats lookup (count, latestDate, versionTag) built in a single O(N) pass per snapshot.
    static func folderStats(for normalizedFolderPath: String) -> SharedFolderStats {
        let snapshot = load()
        let statsMap: [String: SharedFolderStats] = cacheLock.withLock {
            if let existing = cachedFolderStats {
                return existing
            }
            let built = buildFolderStats(for: snapshot)
            cachedFolderStats = built
            return built
        }
        return statsMap[normalizedFolderPath] ?? SharedFolderStats(count: 0, latestDate: nil, versionTag: "c0-t0")
    }

    /// O(1) lookup of a bridge record by normalized relative path using the cached index.
    static func findRecord(normalizedRelativePath norm: String) -> SharedMediaRecord? {
        let snapshot = load()
        let index: [String: SharedMediaRecord] = cacheLock.withLock {
            if let existing = cachedPathIndex {
                return existing
            }
            let built = buildPathIndex(for: snapshot)
            cachedPathIndex = built
            return built
        }
        return index[norm]
    }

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
                let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
                cacheLock.withLock {
                    cachedModDate = modDate
                    cachedFileSize = size
                    cachedInode = inode
                    cachedSnapshot = snapshot
                    cachedPathIndex = nil
                    cachedFolderStats = nil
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
        let inode = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value

        if let modDate, let size {
            if let hit = cacheLock.withLock({ () -> SharedCatalogSnapshot? in
                guard cachedModDate == modDate,
                      cachedFileSize == size,
                      cachedInode == inode else { return nil }
                return cachedSnapshot
            }) {
                return hit
            }
        }

        // Single-flight decode so concurrent File Provider threads never decode a 15-20 MB
        // 50K-item catalog_snapshot.json in parallel.
        return loadLock.withLock {
            let freshAttrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let freshModDate = freshAttrs?[.modificationDate] as? Date
            let freshSize = (freshAttrs?[.size] as? NSNumber)?.int64Value
            let freshInode = (freshAttrs?[.systemFileNumber] as? NSNumber)?.uint64Value

            if let freshModDate, let freshSize {
                if let hit = cacheLock.withLock({ () -> SharedCatalogSnapshot? in
                    guard cachedModDate == freshModDate,
                          cachedFileSize == freshSize,
                          cachedInode == freshInode else { return nil }
                    return cachedSnapshot
                }) {
                    return hit
                }
            }

            guard let data = try? Data(contentsOf: url) else {
                clearMemoryCache()
                return .empty
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let decoded = (try? decoder.decode(SharedCatalogSnapshot.self, from: data)) ?? .empty
            if let freshModDate, let freshSize {
                cacheLock.withLock {
                    cachedModDate = freshModDate
                    cachedFileSize = freshSize
                    cachedInode = freshInode
                    cachedSnapshot = decoded
                    cachedPathIndex = nil
                    cachedFolderStats = nil
                }
            }
            return decoded
        }
    }
}
