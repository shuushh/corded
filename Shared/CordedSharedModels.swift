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

enum SharedCatalogStore {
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
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
        }
    }

    static func load() -> SharedCatalogSnapshot {
        guard let url = SharedConstants.catalogFileURL,
              let data = try? Data(contentsOf: url) else {
            return .empty
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(SharedCatalogSnapshot.self, from: data)) ?? .empty
    }
}
