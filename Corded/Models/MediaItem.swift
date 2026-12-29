import AppKit
import Foundation
import ImageCaptureCore

enum MediaSource: Equatable, Hashable {
    case iPhone(deviceID: String)
    case androidADB(serial: String)
    case androidMTP(busLocation: UInt32, devNum: UInt8)
}

struct MediaItem: Identifiable, Hashable {
    let id: String
    let deviceID: String
    let filename: String
    let sanitizedFilename: String
    let remotePath: String?
    let mtpObjectID: UInt32?
    let kind: SharedMediaKind
    let fileSize: Int64
    let creationDate: Date
    let source: MediaSource
    var folderName: String = "Media"

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    var formattedDate: String {
        Self.dateFormatter.string(from: creationDate)
    }

    var shortTime: String {
        Self.timeFormatter.string(from: creationDate)
    }

    var fileExtension: String {
        (sanitizedFilename as NSString).pathExtension.uppercased()
    }

    private static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .short
        return df
    }()

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .none
        df.timeStyle = .short
        return df
    }()
}

struct TimelineSection: Identifiable {
    let id: String
    let date: Date
    let title: String
    let items: [MediaItem]

    var totalBytes: Int64 {
        items.reduce(0) { $0 + $1.fileSize }
    }

    var formattedTotalSize: String {
        ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }
}

struct YearTimelineGroup: Identifiable {
    let year: Int
    let title: String
    let items: [MediaItem]
    let months: [TimelineSection]

    var id: Int { year }

    var totalBytes: Int64 {
        items.reduce(0) { $0 + $1.fileSize }
    }

    var formattedTotalSize: String {
        ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }
}

enum MediaGroupingMode: String, CaseIterable, Identifiable {
    case yearAndMonth = "Year & Month"
    case yearOnly = "Year Only"
    case none = "None (Flat)"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .yearAndMonth: return "Year & Month"
        case .yearOnly: return "By Year"
        case .none: return "Ungrouped"
        }
    }
}

enum MediaSortOption: String, CaseIterable, Identifiable {
    case dateNewest = "Date (Newest First)"
    case dateOldest = "Date (Oldest First)"
    case nameAscending = "Name (A–Z)"
    case nameDescending = "Name (Z–A)"
    case sizeLargest = "Size (Largest First)"
    case sizeSmallest = "Size (Smallest First)"
    case kind = "Kind (Photos / Videos)"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .dateNewest: return "Newest"
        case .dateOldest: return "Oldest"
        case .nameAscending: return "Name A–Z"
        case .nameDescending: return "Name Z–A"
        case .sizeLargest: return "Largest"
        case .sizeSmallest: return "Smallest"
        case .kind: return "Kind"
        }
    }
}

enum MediaFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case photos = "Photos"
    case videos = "Videos"

    var id: String { rawValue }
}

enum ViewLayoutMode: String, CaseIterable, Identifiable {
    case grid = "Grid"
    case list = "List"

    var id: String { rawValue }
}
