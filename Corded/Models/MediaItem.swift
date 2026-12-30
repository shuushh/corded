import Foundation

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
        creationDate.formatted(date: .abbreviated, time: .shortened)
    }

    var shortTime: String {
        creationDate.formatted(date: .omitted, time: .shortened)
    }

    var fileExtension: String {
        (sanitizedFilename as NSString).pathExtension.uppercased()
    }
}

struct TimelineDaySection: Identifiable {
    let id: String
    let date: Date
    let title: String
    let items: [MediaItem]
    let totalBytes: Int64
    let formattedTotalSize: String

    init(id: String, date: Date, title: String, items: [MediaItem]) {
        self.id = id
        self.date = date
        self.title = title
        self.items = items
        let sum = items.reduce(Int64(0)) { $0 + $1.fileSize }
        self.totalBytes = sum
        self.formattedTotalSize = ByteCountFormatter.string(fromByteCount: sum, countStyle: .file)
    }
}

struct TimelineSection: Identifiable {
    let id: String
    let date: Date
    let title: String
    let items: [MediaItem]
    let days: [TimelineDaySection]
    let totalBytes: Int64
    let formattedTotalSize: String

    init(id: String, date: Date, title: String, items: [MediaItem], days: [TimelineDaySection] = []) {
        self.id = id
        self.date = date
        self.title = title
        self.items = items
        self.days = days
        let sum = items.reduce(Int64(0)) { $0 + $1.fileSize }
        self.totalBytes = sum
        self.formattedTotalSize = ByteCountFormatter.string(fromByteCount: sum, countStyle: .file)
    }
}

struct YearTimelineGroup: Identifiable {
    let year: Int
    let title: String
    let items: [MediaItem]
    let months: [TimelineSection]
    let totalBytes: Int64
    let formattedTotalSize: String

    var id: Int { year }

    init(year: Int, title: String, items: [MediaItem], months: [TimelineSection]) {
        self.year = year
        self.title = title
        self.items = items
        self.months = months
        let sum = items.reduce(Int64(0)) { $0 + $1.fileSize }
        self.totalBytes = sum
        self.formattedTotalSize = ByteCountFormatter.string(fromByteCount: sum, countStyle: .file)
    }
}

enum MediaGroupingMode: String, CaseIterable, Identifiable {
    case none = "None"
    case yearOnly = "Year"
    case yearAndMonth = "Year & Month"

    static let subdivideByDayStorageKey = "mediaGroupingSubdivideByDay"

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
