import Foundation

enum ADBConnectionState: Equatable {
    case authorized(serial: String, model: String)
    case unauthorized(serial: String)
    case mtpOnly
    case unavailable(reason: String)

    var isAuthorized: Bool {
        if case .authorized = self { return true }
        return false
    }

    var isUnauthorized: Bool {
        if case .unauthorized = self { return true }
        return false
    }

    var unauthorizedSerial: String? {
        if case .unauthorized(let serial) = self { return serial }
        return nil
    }

    var isUnavailable: Bool {
        if case .unavailable = self { return true }
        return false
    }

    var unavailableReason: String? {
        if case .unavailable(let reason) = self { return reason }
        return nil
    }
}

struct DeviceStorageVolume: Identifiable, Hashable {
    let id: UInt32
    let name: String
    let freeBytes: Int64
    let totalBytes: Int64

    var usedBytes: Int64 {
        max(0, totalBytes - freeBytes)
    }

    var usedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(usedBytes) / Double(totalBytes)))
    }

    var formattedSummary: String {
        let freeStr = ByteCountFormatter.string(fromByteCount: freeBytes, countStyle: .file)
        let totalStr = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        return "\(name) • \(freeStr) free of \(totalStr)"
    }
}

struct ConnectedDevice: Identifiable, Hashable {
    let id: String
    var name: String
    var model: String
    var serial: String
    let kind: SharedDeviceKind
    var transport: SharedTransportMode
    var mtpBusLocation: UInt32?
    var mtpDevNum: UInt8?
    var isLockedOrPasscodeRequired: Bool = false
    var iCloudPhotosEnabled: Bool = false
    var iCloudOptimizeStorage: Bool = false
    var storageVolumes: [DeviceStorageVolume] = []
    var rootFolders: [String] = []

    var systemIconName: String {
        switch kind {
        case .iPhone:
            return "iphone.gen3"
        case .android:
            return "smartphone"
        }
    }

    var subtitle: String {
        switch transport {
        case .imageCapture:
            return isLockedOrPasscodeRequired ? "Unlock iPhone & Trust" : "Apple USB"
        case .adbTurbo:
            return "ADB Turbo"
        case .mtpFallback:
            return "MTP Plug-and-Play"
        }
    }
}
