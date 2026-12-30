import AppKit
import Combine
import CryptoKit
import FileProvider
import Foundation
import UniformTypeIdentifiers

struct TransferProgressState: Equatable {
    var isTransferring: Bool = false
    var currentFileName: String = ""
    var completedFiles: Int = 0
    var totalFiles: Int = 0
    var skippedDuplicates: Int = 0
    var failedFiles: Int = 0
    var currentFileBytes: Int64 = 0
    var currentFileTotalBytes: Int64 = 1
    var totalBytesTransferred: Int64 = 0
    var speedMBps: Double = 0.0
    var statusMessage: String = ""

    var overallFraction: Double {
        guard totalFiles > 0 else { return 0 }
        let fileFraction = min(1.0, Double(currentFileBytes) / Double(max(currentFileTotalBytes, 1)))
        return min(1.0, (Double(completedFiles) + fileFraction) / Double(totalFiles))
    }
}

@MainActor
final class TransferCoordinator: ObservableObject {
    @Published var devices: [ConnectedDevice] = []
    @Published var selectedDeviceID: String?
    @Published var mediaItems: [MediaItem] = [] {
        didSet { recomputeFilteredAndGroupedMedia() }
    }
    @Published private(set) var filteredMediaItems: [MediaItem] = []
    @Published private(set) var yearGroups: [YearTimelineGroup] = []
    @Published var thumbnails: [String: NSImage] = [:]
    @Published var videoDurations: [String: TimeInterval] = [:]
    @Published var selectedItemIDs: Set<String> = [] {
        didSet { recomputeSelectionMetrics() }
    }
    @Published private(set) var visibleSelectedCount: Int = 0
    @Published private(set) var selectedTotalSizeText: String = "Zero KB"

    @Published var filter: MediaFilter = .all {
        didSet { recomputeFilteredAndGroupedMedia() }
    }
    @Published var sortOption: MediaSortOption = .dateNewest {
        didSet { recomputeFilteredAndGroupedMedia() }
    }
    @Published var groupingMode: MediaGroupingMode = .yearAndMonth {
        didSet { recomputeFilteredAndGroupedMedia() }
    }
    @Published var subdivideByDay: Bool = UserDefaults.standard.bool(forKey: MediaGroupingMode.subdivideByDayStorageKey) {
        didSet {
            guard oldValue != subdivideByDay else { return }
            UserDefaults.standard.set(subdivideByDay, forKey: MediaGroupingMode.subdivideByDayStorageKey)
            recomputeFilteredAndGroupedMedia()
        }
    }
    @Published var layoutMode: ViewLayoutMode = .grid
    @Published var searchText: String = "" {
        didSet {
            guard oldValue != searchText else { return }
            scheduleDebouncedSearchRecompute()
        }
    }

    @Published var useFasterADBMode: Bool = true {
        didSet {
            guard oldValue != useFasterADBMode, !suppressADBToggleSideEffect else { return }
            handleADBTurboToggleChanged()
        }
    }
    @Published var adbState: ADBConnectionState = .mtpOnly {
        didSet {
            if oldValue != adbState {
                signalFinderDomainRefresh()
            }
        }
    }
    @Published var showADBSetupCard: Bool = false

    @Published var destinationURL: URL
    @Published var duplicatePolicy: DuplicateResolutionPolicy = .skipMatchingOrRename
    @Published var progress = TransferProgressState()
    @Published var isRefreshingMedia: Bool = false
    @Published var scanStatusText: String = ""
    @Published var bannerNotice: String?
    @Published var finderDomainStatus: String = "Connecting…"
    @Published var finderCacheSummary: String = "Checking…"
    @Published var finderCachedItemCount: Int = 0
    @Published var finderCachedBytes: Int64 = 0
    @Published var isClearingFinderCache: Bool = false
    @Published var finderCacheActionMessage: String?
    @Published var standaloneIPhoneFinderEnabled: Bool = false {
        didSet {
            guard oldValue != standaloneIPhoneFinderEnabled else { return }
            FinderSettingsStore.save(
                FinderExtensionSettings(standaloneIPhoneFinderEnabled: standaloneIPhoneFinderEnabled)
            )
            signalFinderDomainRefresh()
        }
    }

    private let iPhoneManager = IPhoneDeviceManager()
    private let androidManager = AndroidDeviceManager()

    private var iPhoneDevices: [ConnectedDevice] = []
    private var androidDevices: [ConnectedDevice] = []
    private var mediaCacheByDevice: [String: [MediaItem]] = [:]
    private var mediaByID: [String: MediaItem] = [:]
    private var storageMetadataByDevice: [String: (model: String, serial: String, volumes: [DeviceStorageVolume], folders: [String])] = [:]
    private var importedRecords: [SharedMediaRecord] = []
    private var searchDebounceTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    private let catalogWriteQueue = DispatchQueue(label: "com.corded.app.catalog-write", qos: .utility)

    private final class TransferCancelToken: @unchecked Sendable {
        let id = UUID()
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool {
            lock.withLock { cancelled }
        }

        func cancel() {
            lock.withLock { cancelled = true }
        }
    }

    private final class HostHeartbeatGate: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false

        func writeActiveIfRunning() -> Bool {
            lock.withLock {
                guard !stopped else { return false }
                SharedConstants.setHostAppActiveMarker(true)
                return true
            }
        }

        func stopAndClearMarker() {
            lock.withLock {
                stopped = true
                SharedConstants.setHostAppActiveMarker(false)
            }
        }
    }

    private final class CatalogSyncState: @unchecked Sendable {
        var lastSyncedFingerprint: String = ""
        var lastSignaledFolderIDs: Set<String> = []
    }

    private var deviceRefreshTask: Task<Void, Never>?
    private var hostHeartbeatTask: Task<Void, Never>?
    private var finderRequestTask: Task<Void, Never>?
    private var mediaScanTask: Task<Void, Never>?
    private var activeScanToken: TransferCancelToken?
    private var transferTask: Task<Void, Never>?
    private var activeBatchCancelToken: TransferCancelToken?
    private var cancelRequested = false
    private var isProcessingFinderPull = false
    private var hasShutDown = false
    private let heartbeatGate = HostHeartbeatGate()
    private var securityScopedDestination: URL?
    private let catalogSyncState = CatalogSyncState()
    private var thumbnailOrder: [String] = []
    private static let maxCachedThumbnails = 400
    private var inFlightThumbnailIDs: Set<String> = []
    private var pendingAndroidThumbnailQueue: [MediaItem] = []
    private var deferredThumbnailItems: [MediaItem] = []
    private var androidThumbnailWorkerTask: Task<Void, Never>?
    private var suppressADBToggleSideEffect = false

    private static let destinationBookmarkKey = "CordedDestinationBookmark"

    init() {
        self.destinationURL = SharedConstants.defaultDestinationURL
        self.standaloneIPhoneFinderEnabled = FinderSettingsStore.load().standaloneIPhoneFinderEnabled

        restoreSavedDestinationBookmark()
        // Never leave destination pointing inside the hidden Library/Containers sandbox path
        if destinationURL.path.contains("/Library/Containers/") {
            destinationURL = SharedConstants.defaultDestinationURL
        }
        ensureDestinationDirectoryExists()
        // Immediately mark host app active before registering the FileProvider domain & scanning
        SharedConstants.setHostAppActiveMarker(true)
        startHostHeartbeat()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            _ = self?.heartbeatGate.writeActiveIfRunning()
        }
        wireManagers()
        registerFileProviderDomain()
        purgeBridgeStagingAndLegacyMirror()
        startMonitoringDevices()
        startFinderRequestBridge()
        Task { await refreshFinderCacheMetrics() }
    }

    // MARK: - Computed Properties

    var selectedDevice: ConnectedDevice? {
        devices.first(where: { $0.id == selectedDeviceID })
    }

    var hasAndroidDevice: Bool {
        !androidDevices.isEmpty
    }

    private func recomputeFilteredAndGroupedMedia() {
        let filtered = mediaItems.filter { item in
            switch filter {
            case .all: break
            case .photos: if item.kind != .photo { return false }
            case .videos: if item.kind != .video { return false }
            }
            if !searchText.isEmpty {
                return item.filename.localizedCaseInsensitiveContains(searchText)
            }
            return true
        }
        let sorted = sortItems(filtered, by: sortOption)
        filteredMediaItems = sorted
        recomputeSelectionMetrics()

        guard groupingMode != .none else {
            yearGroups = []
            return
        }

        let calendar = Calendar.current
        let byYear = Dictionary(grouping: sorted) { item in
            calendar.component(.year, from: item.creationDate)
        }
        let ascending = (sortOption == .dateOldest)
        let sortedYears = byYear.keys.sorted { ascending ? ($0 < $1) : ($0 > $1) }

        yearGroups = sortedYears.map { year in
            let yearItems = byYear[year] ?? []
            let byMonth = Dictionary(grouping: yearItems) { item -> Date in
                let comps = calendar.dateComponents([.year, .month], from: item.creationDate)
                return calendar.date(from: comps) ?? item.creationDate
            }
            let sortedMonths = byMonth.keys.sorted { ascending ? ($0 < $1) : ($0 > $1) }
            let monthSections = sortedMonths.map { monthDate in
                let monthItems = byMonth[monthDate] ?? []
                let daySections: [TimelineDaySection]
                if groupingMode == .yearAndMonth && subdivideByDay {
                    let byDay = Dictionary(grouping: monthItems) { item in
                        calendar.startOfDay(for: item.creationDate)
                    }
                    let sortedDays = byDay.keys.sorted { ascending ? ($0 < $1) : ($0 > $1) }
                    daySections = sortedDays.map { dayDate in
                        TimelineDaySection(
                            id: "\(year)-\(monthDate.timeIntervalSince1970)-\(dayDate.timeIntervalSince1970)",
                            date: dayDate,
                            title: Self.formattedDayTitle(for: dayDate, calendar: calendar),
                            items: byDay[dayDate] ?? []
                        )
                    }
                } else {
                    daySections = []
                }
                return TimelineSection(
                    id: "\(year)-\(monthDate.timeIntervalSince1970)",
                    date: monthDate,
                    title: Self.monthYearFormatter.string(from: monthDate),
                    items: monthItems,
                    days: daySections
                )
            }
            return YearTimelineGroup(
                year: year,
                title: "\(year)",
                items: yearItems,
                months: monthSections
            )
        }
    }

    private func sortItems(_ items: [MediaItem], by option: MediaSortOption) -> [MediaItem] {
        switch option {
        case .dateNewest:
            return items.sorted {
                if $0.creationDate != $1.creationDate { return $0.creationDate > $1.creationDate }
                return $0.sanitizedFilename.localizedStandardCompare($1.sanitizedFilename) == .orderedAscending
            }
        case .dateOldest:
            return items.sorted {
                if $0.creationDate != $1.creationDate { return $0.creationDate < $1.creationDate }
                return $0.sanitizedFilename.localizedStandardCompare($1.sanitizedFilename) == .orderedAscending
            }
        case .nameAscending:
            return items.sorted {
                $0.sanitizedFilename.localizedStandardCompare($1.sanitizedFilename) == .orderedAscending
            }
        case .nameDescending:
            return items.sorted {
                $0.sanitizedFilename.localizedStandardCompare($1.sanitizedFilename) == .orderedDescending
            }
        case .sizeLargest:
            return items.sorted {
                if $0.fileSize != $1.fileSize { return $0.fileSize > $1.fileSize }
                return $0.creationDate > $1.creationDate
            }
        case .sizeSmallest:
            return items.sorted {
                if $0.fileSize != $1.fileSize { return $0.fileSize < $1.fileSize }
                return $0.creationDate > $1.creationDate
            }
        case .kind:
            return items.sorted {
                if $0.kind != $1.kind {
                    // Photos first, then Videos
                    return $0.kind == .photo && $1.kind == .video
                }
                let extOrder = $0.fileExtension.localizedStandardCompare($1.fileExtension)
                if extOrder != .orderedSame {
                    return extOrder == .orderedAscending
                }
                return $0.creationDate > $1.creationDate
            }
        }
    }

    private func scheduleDebouncedSearchRecompute() {
        searchDebounceTask?.cancel()
        if searchText.isEmpty {
            recomputeFilteredAndGroupedMedia()
            return
        }
        searchDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard let self, !Task.isCancelled else { return }
            self.recomputeFilteredAndGroupedMedia()
        }
    }

    private func recomputeSelectionMetrics() {
        guard !selectedItemIDs.isEmpty else {
            visibleSelectedCount = 0
            selectedTotalSizeText = "Zero KB"
            return
        }
        var count = 0
        var totalBytes: Int64 = 0
        for item in filteredMediaItems where selectedItemIDs.contains(item.id) {
            count += 1
            totalBytes += item.fileSize
        }
        visibleSelectedCount = count
        selectedTotalSizeText = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }

    private func rebuildMediaIDIndex() {
        var map: [String: MediaItem] = [:]
        for list in mediaCacheByDevice.values {
            for item in list {
                map[item.id] = item
            }
        }
        mediaByID = map
    }

    var abbreviatedDestinationPath: String {
        SharedConstants.abbreviatedDisplayPath(for: destinationURL)
    }

    private static let monthYearFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "MMMM yyyy"
        return df
    }()

    private static let dayMonthFormatter: DateFormatter = {
        let df = DateFormatter()
        df.setLocalizedDateFormatFromTemplate("MMM d")
        return df
    }()

    private static func formattedDayTitle(for dayDate: Date, calendar: Calendar) -> String {
        if calendar.isDateInToday(dayDate) {
            return "Today"
        }
        if calendar.isDateInYesterday(dayDate) {
            return "Yesterday"
        }
        return dayMonthFormatter.string(from: dayDate)
    }

    func toggleSelection(for items: [MediaItem]) {
        let ids = Set(items.map(\.id))
        if ids.isSubset(of: selectedItemIDs) {
            selectedItemIDs.subtract(ids)
        } else {
            selectedItemIDs.formUnion(ids)
        }
    }

    func areAllSelected(_ items: [MediaItem]) -> Bool {
        guard !items.isEmpty, !selectedItemIDs.isEmpty else { return false }
        return items.allSatisfy { selectedItemIDs.contains($0.id) }
    }

    func selectedCount(in items: [MediaItem]) -> Int {
        guard !items.isEmpty, !selectedItemIDs.isEmpty else { return 0 }
        var count = 0
        for item in items where selectedItemIDs.contains(item.id) {
            count += 1
        }
        return count
    }

    func toggleSelection(for daySection: TimelineDaySection) {
        toggleSelection(for: daySection.items)
    }

    func isDayFullySelected(_ daySection: TimelineDaySection) -> Bool {
        areAllSelected(daySection.items)
    }

    func toggleSelection(for section: TimelineSection) {
        toggleSelection(for: section.items)
    }

    func isSectionFullySelected(_ section: TimelineSection) -> Bool {
        areAllSelected(section.items)
    }

    func toggleSelection(for yearGroup: YearTimelineGroup) {
        toggleSelection(for: yearGroup.items)
    }

    func isYearFullySelected(_ yearGroup: YearTimelineGroup) -> Bool {
        areAllSelected(yearGroup.items)
    }

    func formattedDuration(for itemID: String) -> String? {
        guard let seconds = videoDurations[itemID], seconds > 0 else { return nil }
        let total = Int(seconds.rounded())
        let hrs = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if hrs > 0 {
            return String(format: "%d:%02d:%02d", hrs, mins, secs)
        }
        return String(format: "%d:%02d", mins, secs)
    }

    // MARK: - Lifecycle

    func shutdown() {
        guard !hasShutDown else { return }
        hasShutDown = true

        hostHeartbeatTask?.cancel()
        hostHeartbeatTask = nil
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }

        deviceRefreshTask?.cancel()
        finderRequestTask?.cancel()
        androidThumbnailWorkerTask?.cancel()
        cancelMediaScan()
        activeBatchCancelToken?.cancel()
        cancelRequested = true
        transferTask?.cancel()
        iPhoneManager.stop()
        androidManager.shutdownCleanly()
        securityScopedDestination?.stopAccessingSecurityScopedResource()
        // Mark host app inactive for Finder File Provider before quitting
        heartbeatGate.stopAndClearMarker()
        SharedCatalogStore.save(.empty)
        signalFinderDomainRefresh()
    }

    private func startHostHeartbeat() {
        hostHeartbeatTask?.cancel()
        let gate = heartbeatGate
        hostHeartbeatTask = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                guard gate.writeActiveIfRunning() else { return }
                try? await Task.sleep(nanoseconds: 4_000_000_000)
            }
        }
    }

    private func cancelMediaScan() {
        activeScanToken?.cancel()
        activeScanToken = nil
        mediaScanTask?.cancel()
        mediaScanTask = nil
        isRefreshingMedia = false
        scanStatusText = ""
    }

    private func storeThumbnail(_ image: NSImage, for itemID: String) {
        if thumbnails[itemID] == nil {
            thumbnailOrder.append(itemID)
            if thumbnailOrder.count > Self.maxCachedThumbnails {
                let evicted = thumbnailOrder.removeFirst()
                thumbnails.removeValue(forKey: evicted)
                videoDurations.removeValue(forKey: evicted)
            }
        }
        thumbnails[itemID] = image
    }

    private func clearThumbnailCache() {
        androidThumbnailWorkerTask?.cancel()
        androidThumbnailWorkerTask = nil
        pendingAndroidThumbnailQueue.removeAll()
        deferredThumbnailItems.removeAll()
        inFlightThumbnailIDs.removeAll()
        thumbnails.removeAll()
        thumbnailOrder.removeAll()
        videoDurations.removeAll()
    }

    private func wireManagers() {
        iPhoneManager.onDevicesChanged = { [weak self] iphones in
            Task { @MainActor in
                self?.iPhoneDevices = iphones
                self?.rebuildDeviceList()
            }
        }

        iPhoneManager.onMediaUpdated = { [weak self] deviceID, items in
            Task { @MainActor in
                guard let self else { return }
                self.mediaCacheByDevice[deviceID] = items
                self.rebuildMediaIDIndex()
                if self.selectedDeviceID == deviceID {
                    self.mediaItems = items
                    if !items.isEmpty,
                       let notice = self.bannerNotice,
                       notice.hasPrefix("Could not open iPhone USB session") {
                        self.bannerNotice = nil
                    }
                }
                self.syncSharedCatalogToFinder()
            }
        }

        iPhoneManager.onThumbnailReceived = { [weak self] itemID, image in
            Task { @MainActor in
                self?.inFlightThumbnailIDs.remove(itemID)
                self?.storeThumbnail(image, for: itemID)
            }
        }

        iPhoneManager.onThumbnailFailed = { [weak self] itemID in
            Task { @MainActor in
                self?.inFlightThumbnailIDs.remove(itemID)
            }
        }

        iPhoneManager.onCatalogLoadingChanged = { [weak self] deviceID, isLoading in
            Task { @MainActor in
                guard let self, self.selectedDeviceID == deviceID else { return }
                self.isRefreshingMedia = isLoading
                self.scanStatusText = isLoading ? "Reading iPhone USB photo library…" : ""
            }
        }

        iPhoneManager.onSessionError = { [weak self] message in
            Task { @MainActor in
                guard let self else { return }
                if let message {
                    self.bannerNotice = message
                } else if self.bannerNotice?.hasPrefix("Could not open iPhone USB session") == true {
                    self.bannerNotice = nil
                }
            }
        }

        androidManager.onADBStateChanged = { [weak self] state in
            Task { @MainActor in
                self?.adbState = state
            }
        }

        androidManager.onADBAuthorizedDetected = { [weak self] entry in
            Task { @MainActor in
                guard let self else { return }
                self.cancelMediaScan()
                if !self.useFasterADBMode {
                    self.suppressADBToggleSideEffect = true
                    self.useFasterADBMode = true
                    self.suppressADBToggleSideEffect = false
                }
                self.adbState = .authorized(serial: entry.serial, model: entry.model)
                self.showADBSetupCard = false
                self.bannerNotice = "ADB Turbo connected (\(entry.model.isEmpty ? entry.serial : entry.model)). Switched automatically from MTP."
                await self.refreshAndroidDevices(forceReloadMedia: true)
            }
        }
    }

    private func startMonitoringDevices() {
        // Gate ImageCaptureCore strictly on actual Apple USB mobile presence so ptpcamerad never hijacks Android MTP!
        let hasAppleInitially = mtp_bridge_has_apple_mobile_usb_device()
        iPhoneManager.syncUSBPresence(hasAppleMobileDevice: hasAppleInitially)

        deviceRefreshTask = Task { [weak self] in
            // Wait cleanly (up to 2.0s) if CordedFileProvider's standalone `fp-adb` daemon is yielding USB
            for _ in 0..<20 {
                if !SharedConstants.isFPADBActiveMarkerPresent || Task.isCancelled { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 150_000_000)
            }

            while !Task.isCancelled {
                guard let self else { return }
                let hasApple = await Task.detached(priority: .utility) {
                    mtp_bridge_has_apple_mobile_usb_device()
                }.value
                self.iPhoneManager.syncUSBPresence(hasAppleMobileDevice: hasApple)

                if !self.progress.isTransferring {
                    if !self.isRefreshingMedia {
                        await self.refreshAndroidDevices(forceReloadMedia: false)
                    } else if self.useFasterADBMode && !self.adbState.isAuthorized {
                        // Even while an MTP scan is running, keep checking ADB so an authorized
                        // phone immediately upgrades to ADB Turbo without waiting for MTP to finish.
                        let check = await self.androidManager.checkADBDevices()
                        self.adbState = check.state
                        if check.state.isAuthorized {
                            self.cancelMediaScan()
                            self.showADBSetupCard = false
                            self.androidManager.stopADBPolling()
                            await self.refreshAndroidDevices(forceReloadMedia: true)
                        }
                    }
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    // MARK: - Device Discovery & ADB Turbo Mode

    func refreshAllDevices() {
        cancelMediaScan()
        bannerNotice = nil
        Task {
            await refreshAndroidDevices(forceReloadMedia: true)
            let hasApple = await Task.detached(priority: .utility) {
                mtp_bridge_has_apple_mobile_usb_device()
            }.value
            if let device = selectedDevice, device.kind == .iPhone {
                iPhoneManager.refreshDevice(id: device.id)
            } else {
                iPhoneManager.resyncConnectedDevices(hasAppleMobileDevice: hasApple)
            }
        }
    }

    private func handleADBTurboToggleChanged() {
        if useFasterADBMode {
            Task { [weak self] in
                guard let self else { return }
                let live = await self.androidManager.checkADBDevices()
                self.adbState = live.state
                if live.state.isAuthorized {
                    self.showADBSetupCard = false
                    self.androidManager.stopADBPolling()
                    self.cancelMediaScan()
                    await self.refreshAndroidDevices(forceReloadMedia: true)
                } else if self.hasAndroidDevice || live.state.isUnauthorized {
                    self.showADBSetupCard = true
                    if case .unavailable = live.state {
                        self.androidManager.stopADBPolling()
                    } else {
                        self.androidManager.startADBPolling()
                    }
                } else {
                    self.showADBSetupCard = false
                    self.androidManager.stopADBPolling()
                }
            }
        } else {
            showADBSetupCard = false
            androidManager.stopADBPolling()
            cancelMediaScan()
            Task { await refreshAndroidDevices(forceReloadMedia: true) }
        }
    }

    func toggleADBSetupCard() {
        guard !adbState.isAuthorized else {
            showADBSetupCard = false
            androidManager.stopADBPolling()
            return
        }
        showADBSetupCard.toggle()
        if showADBSetupCard {
            if case .unavailable = adbState {
                androidManager.stopADBPolling()
            } else {
                androidManager.startADBPolling()
            }
        } else {
            androidManager.stopADBPolling()
        }
    }

    func dismissADBSetupCard() {
        showADBSetupCard = false
        if !adbState.isAuthorized {
            androidManager.stopADBPolling()
        }
    }

    func clearSearchAndFilters() {
        searchText = ""
        filter = .all
    }

    func refreshAndroidDevices(forceReloadMedia: Bool) async {
        let previousSelected = selectedDevice
        let hadAndroidPreviously = !androidDevices.isEmpty
        let discovery = await androidManager.discoverAndroidDevices(preferADBTurbo: useFasterADBMode)
        self.adbState = discovery.adbState

        // Enrich detected Android devices with any previously inspected model/storage metadata
        self.androidDevices = discovery.devices.map { dev in
            var copy = dev
            if let meta = storageMetadataByDevice[dev.id] {
                if !meta.model.isEmpty { copy.name = meta.model; copy.model = meta.model }
                if !meta.serial.isEmpty { copy.serial = meta.serial }
                copy.storageVolumes = meta.volumes
                copy.rootFolders = meta.folders
            }
            return copy
        }

        if discovery.adbState.isAuthorized {
            self.showADBSetupCard = false
            self.androidManager.stopADBPolling()
        } else if hadAndroidPreviously && self.androidDevices.isEmpty && !discovery.adbState.isUnauthorized {
            // Stop polling and dismiss setup guide automatically if an Android phone was unplugged
            self.showADBSetupCard = false
            self.androidManager.stopADBPolling()
        }

        rebuildDeviceList()

        if let prev = previousSelected, prev.kind == .android,
           let newAndroid = androidDevices.first,
           prev.id != newAndroid.id {
            selectedDeviceID = newAndroid.id
            clearThumbnailCache()
            await loadMedia(for: newAndroid, force: true)
        } else if forceReloadMedia, let active = selectedDevice, active.kind == .android {
            await loadMedia(for: active, force: true)
        }
    }

    private func rebuildDeviceList() {
        let combined = iPhoneDevices + androidDevices
        self.devices = combined

        // Prune stale caches from disconnected devices so Finder & lookups never see old device items
        let activeIDs = Set(combined.map(\.id))
        mediaCacheByDevice = mediaCacheByDevice.filter { activeIDs.contains($0.key) }
        storageMetadataByDevice = storageMetadataByDevice.filter { activeIDs.contains($0.key) }
        rebuildMediaIDIndex()

        if let currentID = selectedDeviceID, combined.contains(where: { $0.id == currentID }) {
            // Keep current selection; if it has no media loaded yet and isn't scanning, kick off load
            if let active = combined.first(where: { $0.id == currentID }),
               active.kind == .android,
               (mediaCacheByDevice[active.id]?.isEmpty ?? true),
               !isRefreshingMedia,
               storageMetadataByDevice[active.id] == nil {
                Task { await loadMedia(for: active, force: false) }
            }
        } else if let first = combined.first {
            selectedDeviceID = first.id
            clearThumbnailCache()
            Task { await loadMedia(for: first, force: false) }
        } else {
            selectedDeviceID = nil
            mediaItems = []
            selectedItemIDs = []
            clearThumbnailCache()
        }

        syncSharedCatalogToFinder()
    }

    func selectDevice(_ device: ConnectedDevice) {
        if selectedDeviceID != device.id {
            cancelMediaScan()
            selectedDeviceID = device.id
            selectedItemIDs = []
            clearThumbnailCache()
            if device.kind != .android {
                showADBSetupCard = false
                androidManager.stopADBPolling()
            }
        }
        Task {
            await loadMedia(for: device, force: false)
        }
    }

    func loadMedia(for device: ConnectedDevice, force: Bool, folderFilter: String? = nil) async {
        if !force, folderFilter == nil, let cached = mediaCacheByDevice[device.id], !cached.isEmpty {
            if selectedDeviceID == device.id {
                mediaItems = cached
                for item in filteredMediaItems.prefix(40) {
                    loadThumbnailIfNeeded(for: item)
                }
            }
            return
        }

        if device.kind == .iPhone {
            let items = iPhoneManager.mediaItems(for: device.id)
            mediaCacheByDevice[device.id] = items
            if selectedDeviceID == device.id {
                mediaItems = items
                let isLoading = iPhoneManager.isLoadingCatalog(for: device.id)
                isRefreshingMedia = isLoading
                scanStatusText = isLoading ? "Reading iPhone USB photo library…" : ""
            }
            syncSharedCatalogToFinder()
            return
        }

        cancelMediaScan()
        let scanToken = TransferCancelToken()
        activeScanToken = scanToken
        isRefreshingMedia = true
        scanStatusText = "Connecting to Android storage…"
        if folderFilter == nil {
            mediaItems = []
            mediaCacheByDevice[device.id] = []
        }

        // Step 1 (< 1s): Immediately inspect storage volumes, real device name, and folders
        if device.transport == .mtpFallback, let bus = device.mtpBusLocation, let devNum = device.mtpDevNum {
            do {
                let info = try await androidManager.inspectMTPStorage(busLocation: bus, devNum: devNum)
                guard !scanToken.isCancelled else { return }
                storageMetadataByDevice[device.id] = (info.modelName, info.serial, info.volumes, info.rootFolders)
                applyMetadata(for: device.id, model: info.modelName, serial: info.serial, volumes: info.volumes, folders: info.rootFolders)

                if info.volumes.isEmpty {
                    bannerNotice = "Your Android phone is connected but storage is locked. Unlock the phone and choose \"File Transfer\" in the USB notification."
                    isRefreshingMedia = false
                    scanStatusText = ""
                    return
                }
                scanStatusText = "Scanning \(folderFilter ?? (info.rootFolders.first ?? "DCIM"))…"
            } catch {
                if !scanToken.isCancelled {
                    bannerNotice = error.localizedDescription
                    isRefreshingMedia = false
                    scanStatusText = ""
                }
                return
            }
        } else if device.transport == .adbTurbo {
            let volumes = await androidManager.inspectADBStorage(serial: device.serial)
            guard !scanToken.isCancelled else { return }
            let folders = ["DCIM", "Pictures", "Movies", "Download"]
            storageMetadataByDevice[device.id] = (device.name, device.serial, volumes, folders)
            applyMetadata(for: device.id, model: device.name, serial: device.serial, volumes: volumes, folders: folders)
            scanStatusText = "Listing media via ADB Turbo…"
        }

        // Step 2: Stream media batches directly into the UI so photos/videos appear within 1–2 seconds!
        let targetDeviceID = device.id
        var seenIDs = Set(mediaItems.map(\.id))
        let pendingBatchesLock = NSLock()
        var pendingBatchQueue: [[MediaItem]] = []
        var batchDrainScheduled = false

        mediaScanTask = Task { [weak self] in
            guard let self else { return }
            var wasTruncated = false
            var lastUIUpdate = Date.distantPast

            let applyPendingBatches: @MainActor (Bool) -> Void = { [weak self] force in
                guard let self, self.selectedDeviceID == targetDeviceID, !scanToken.isCancelled else {
                    pendingBatchesLock.withLock {
                        pendingBatchQueue.removeAll()
                        batchDrainScheduled = false
                    }
                    return
                }
                let drained: [[MediaItem]] = pendingBatchesLock.withLock {
                    let copy = pendingBatchQueue
                    pendingBatchQueue.removeAll()
                    batchDrainScheduled = false
                    return copy
                }
                var fresh: [MediaItem] = []
                for batch in drained {
                    for item in batch where seenIDs.insert(item.id).inserted {
                        fresh.append(item)
                    }
                }
                guard !fresh.isEmpty else { return }

                let wasEmpty = self.mediaItems.isEmpty
                var updated = self.mediaItems
                updated.append(contentsOf: fresh)
                for item in fresh {
                    self.mediaByID[item.id] = item
                }
                // Only pay the full O(N log N) sort when first items arrive, final flush, or throttled interval
                if force || wasEmpty || Date().timeIntervalSince(lastUIUpdate) >= 0.25 {
                    updated.sort { $0.creationDate > $1.creationDate }
                    lastUIUpdate = Date()
                }
                self.mediaItems = updated
                self.mediaCacheByDevice[targetDeviceID] = updated
                if let lastFolder = fresh.last?.folderName {
                    self.scanStatusText = "Scanning \(lastFolder)… \(updated.count) items found"
                }

                // Kick off initial thumbnails right away on the first batch so previews appear immediately
                if wasEmpty {
                    for item in self.filteredMediaItems.prefix(24) {
                        self.loadThumbnailIfNeeded(for: item)
                    }
                }
            }

            do {
                wasTruncated = try await self.androidManager.streamMedia(
                    for: device,
                    folderFilter: folderFilter,
                    isCancelled: { scanToken.isCancelled },
                    onBatch: { batch in
                        let shouldSchedule: Bool = pendingBatchesLock.withLock {
                            pendingBatchQueue.append(batch)
                            if batchDrainScheduled { return false }
                            batchDrainScheduled = true
                            return true
                        }
                        if shouldSchedule {
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 120_000_000)
                                applyPendingBatches(false)
                            }
                        }
                    }
                )
            } catch {
                if !scanToken.isCancelled {
                    self.bannerNotice = error.localizedDescription
                }
            }

            // Drain any final streamed batches synchronously on MainActor before finishing
            applyPendingBatches(true)

            guard !scanToken.isCancelled else { return }
            if self.selectedDeviceID == targetDeviceID {
                self.isRefreshingMedia = false
                self.scanStatusText = ""
                if wasTruncated {
                    self.bannerNotice = "MTP preview capped at 15,000 items or 5 subfolders deep. Enable ADB Turbo in Settings for full library access."
                }
                self.syncSharedCatalogToFinder()
                self.flushDeferredThumbnails()
                // Kick off throttled real thumbnail extraction for the newest visible items
                for item in self.filteredMediaItems.prefix(40) {
                    self.loadThumbnailIfNeeded(for: item)
                }
            }
        }
    }

    private func applyMetadata(
        for deviceID: String,
        model: String,
        serial: String,
        volumes: [DeviceStorageVolume],
        folders: [String]
    ) {
        for idx in androidDevices.indices where androidDevices[idx].id == deviceID {
            if !model.isEmpty {
                androidDevices[idx].name = model
                androidDevices[idx].model = model
            }
            if !serial.isEmpty {
                androidDevices[idx].serial = serial
            }
            androidDevices[idx].storageVolumes = volumes
            androidDevices[idx].rootFolders = folders
        }
        devices = iPhoneDevices + androidDevices
    }

    // MARK: - Thumbnails (ImageCaptureCore + Local AVAsset/QuickLook + Throttled MTP Queue)

    func loadThumbnailIfNeeded(for item: MediaItem) {
        guard thumbnails[item.id] == nil, !inFlightThumbnailIDs.contains(item.id) else { return }

        // 1. If the exact file already exists in the destination folder (matching filename + byte size),
        // generate a crisp native AVAssetImageGenerator / QLThumbnailGenerator preview locally with zero USB traffic!
        let localCandidate = destinationURL.appendingPathComponent(item.sanitizedFilename, isDirectory: false)
        if FileManager.default.fileExists(atPath: localCandidate.path),
           let attrs = try? FileManager.default.attributesOfItem(atPath: localCandidate.path),
           let localSize = attrs[.size] as? NSNumber,
           (item.fileSize <= 0 || localSize.int64Value == item.fileSize) {
            inFlightThumbnailIDs.insert(item.id)
            Task { [weak self] in
                guard let self else { return }
                let img = await LocalMediaThumbnailer.generateThumbnail(for: localCandidate, isVideo: item.kind == .video)
                let duration = item.kind == .video ? await LocalMediaThumbnailer.extractVideoDuration(for: localCandidate) : nil
                self.inFlightThumbnailIDs.remove(item.id)
                if let img { self.storeThumbnail(img, for: item.id) }
                if let duration { self.videoDurations[item.id] = duration }
            }
            return
        }

        // 2. Otherwise pull directly from the connected device
        switch item.source {
        case .iPhone:
            inFlightThumbnailIDs.insert(item.id)
            iPhoneManager.requestThumbnail(for: item)
        case .androidMTP:
            guard item.mtpObjectID != nil else { return }
            if progress.isTransferring {
                recordDeferredThumbnail(item)
                return
            }
            inFlightThumbnailIDs.insert(item.id)
            if pendingAndroidThumbnailQueue.count >= 50 {
                let dropped = pendingAndroidThumbnailQueue.removeFirst()
                inFlightThumbnailIDs.remove(dropped.id)
            }
            pendingAndroidThumbnailQueue.append(item)
            startAndroidThumbnailWorkerIfNeeded()
        case .androidADB:
            // Pull crisp downsampled in-memory thumbnails for visible photos (<= 20 MB) over ADB Turbo
            guard item.kind == .photo, item.remotePath != nil, item.fileSize > 0, item.fileSize <= 20_000_000 else { return }
            if progress.isTransferring {
                recordDeferredThumbnail(item)
                return
            }
            inFlightThumbnailIDs.insert(item.id)
            // Keep queue responsive to current viewport (cap backlog at 50 newest requests)
            if pendingAndroidThumbnailQueue.count >= 50 {
                let dropped = pendingAndroidThumbnailQueue.removeFirst()
                inFlightThumbnailIDs.remove(dropped.id)
            }
            pendingAndroidThumbnailQueue.append(item)
            startAndroidThumbnailWorkerIfNeeded()
        }
    }

    private func recordDeferredThumbnail(_ item: MediaItem) {
        if let idx = deferredThumbnailItems.firstIndex(where: { $0.id == item.id }) {
            deferredThumbnailItems.remove(at: idx)
        }
        deferredThumbnailItems.append(item)
        if deferredThumbnailItems.count > 60 {
            deferredThumbnailItems.removeFirst(deferredThumbnailItems.count - 60)
        }
    }

    private func flushDeferredThumbnails() {
        guard !progress.isTransferring, !deferredThumbnailItems.isEmpty else { return }
        let items = deferredThumbnailItems
        deferredThumbnailItems.removeAll()
        for item in items {
            loadThumbnailIfNeeded(for: item)
        }
    }

    private func startAndroidThumbnailWorkerIfNeeded() {
        guard androidThumbnailWorkerTask == nil else { return }
        androidThumbnailWorkerTask = Task { [weak self] in
            defer { self?.androidThumbnailWorkerTask = nil }
            while !Task.isCancelled {
                guard let self else { return }
                if self.progress.isTransferring {
                    for queued in self.pendingAndroidThumbnailQueue {
                        self.inFlightThumbnailIDs.remove(queued.id)
                        self.recordDeferredThumbnail(queued)
                    }
                    self.pendingAndroidThumbnailQueue.removeAll()
                    return
                }
                guard !self.pendingAndroidThumbnailQueue.isEmpty else { return }
                let item = self.pendingAndroidThumbnailQueue.removeFirst()
                guard self.thumbnails[item.id] == nil else {
                    self.inFlightThumbnailIDs.remove(item.id)
                    continue
                }

                switch item.source {
                case .androidMTP(let bus, let dev):
                    if let objectID = item.mtpObjectID,
                       let img = await self.androidManager.fetchMTPThumbnail(
                           busLocation: bus,
                           devNum: dev,
                           objectID: objectID,
                           isPhoto: item.kind == .photo
                       ) {
                        self.storeThumbnail(img, for: item.id)
                    }
                case .androidADB(let serial):
                    if let remotePath = item.remotePath,
                       let img = await self.androidManager.fetchADBPhotoThumbnail(serial: serial, remotePath: remotePath, fileSize: item.fileSize) {
                        self.storeThumbnail(img, for: item.id)
                    }
                case .iPhone:
                    break
                }
                self.inFlightThumbnailIDs.remove(item.id)
            }
        }
    }

    // MARK: - Selection Helpers

    func toggleSelection(for item: MediaItem) {
        if selectedItemIDs.contains(item.id) {
            selectedItemIDs.remove(item.id)
        } else {
            selectedItemIDs.insert(item.id)
        }
    }

    func selectAllVisible() {
        selectedItemIDs = Set(filteredMediaItems.map(\.id))
    }

    func clearSelection() {
        selectedItemIDs.removeAll()
    }

    // MARK: - Destination Folder Picker (Minimal Scoped Access)

    func chooseDestinationFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose Transfer Destination Folder"
        panel.prompt = "Select Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = destinationURL

        if panel.runModal() == .OK, let url = panel.url {
            securityScopedDestination?.stopAccessingSecurityScopedResource()
            destinationURL = url
            saveDestinationBookmark(for: url)
            ensureDestinationDirectoryExists()
            syncSharedCatalogToFinder()
        }
    }

    func revealDestinationInFinder() {
        ensureDestinationDirectoryExists()
        NSWorkspace.shared.activateFileViewerSelecting([destinationURL])
    }

    @discardableResult
    private func ensureDestinationDirectoryExists() -> Bool {
        do {
            try FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: true)
            return true
        } catch {
            bannerNotice = "Destination folder \"\(abbreviatedDestinationPath)\" is unavailable (\(error.localizedDescription)). Choose another folder in Settings."
            return false
        }
    }

    private func saveDestinationBookmark(for url: URL) {
        if let data = try? url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            UserDefaults.standard.set(data, forKey: Self.destinationBookmarkKey)
        }
    }

    private func restoreSavedDestinationBookmark() {
        guard let data = UserDefaults.standard.data(forKey: Self.destinationBookmarkKey) else { return }
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: data,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else { return }

        if url.startAccessingSecurityScopedResource() {
            securityScopedDestination = url
            destinationURL = url
            if isStale {
                saveDestinationBookmark(for: url)
            }
        }
    }

    // MARK: - Batch Transfers (Atomic .part, Non-Overwriting, No Auto-Delete)

    func copySelectedToMac() {
        let targets = filteredMediaItems.filter { selectedItemIDs.contains($0.id) }
        guard !targets.isEmpty else { return }
        startCopyToMac(items: targets)
    }

    func cancelTransfer() {
        cancelRequested = true
        let batchGroup = activeBatchCancelToken?.id
        activeBatchCancelToken?.cancel()
        transferTask?.cancel()
        if let batchGroup {
            androidManager.cancelActiveADBTransfers(group: batchGroup)
        }
        iPhoneManager.cancelActiveDownloads()
        progress.statusMessage = "Cancelling copy…"
    }

    func exportSingleItemForDrag(_ item: MediaItem) async throws -> URL {
        guard ensureDestinationDirectoryExists() else {
            throw SafeTransferError.destinationNotDirectory
        }
        if case .androidMTP = item.source {
            cancelMediaScan()
        }
        let dragToken = TransferCancelToken()
        let result = try await transferSingleItem(
            item,
            into: destinationURL,
            cancelGroup: dragToken.id,
            isCancelled: { dragToken.isCancelled }
        ) { _, _ in }
        recordImportedItem(item, finalURL: result.finalURL)
        return result.finalURL
    }

    private func startCopyToMac(items: [MediaItem]) {
        guard !progress.isTransferring else { return }
        // Stop any background MTP scan so USB bandwidth goes 100% to file transfers
        cancelMediaScan()
        guard ensureDestinationDirectoryExists() else { return }

        let batchToken = TransferCancelToken()
        activeBatchCancelToken = batchToken
        cancelRequested = false
        bannerNotice = nil

        progress = TransferProgressState(
            isTransferring: true,
            currentFileName: items.first?.sanitizedFilename ?? "",
            completedFiles: 0,
            totalFiles: items.count,
            skippedDuplicates: 0,
            failedFiles: 0,
            currentFileBytes: 0,
            currentFileTotalBytes: max(items.first?.fileSize ?? 1, 1),
            totalBytesTransferred: 0,
            speedMBps: 0.0,
            statusMessage: "Copying to Mac…"
        )

        let destDir = destinationURL
        let startTime = Date()

        transferTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.cancelRequested = false
                if self.activeBatchCancelToken === batchToken {
                    self.activeBatchCancelToken = nil
                }
            }
            var cumulativeCompletedBytes: Int64 = 0
            var activeFileIndex = -1

            for (index, item) in items.enumerated() {
                if batchToken.isCancelled || self.cancelRequested || Task.isCancelled { break }

                activeFileIndex = index
                let fileIdx = index
                let baseCompletedBytes = cumulativeCompletedBytes
                self.progress.currentFileName = item.sanitizedFilename
                self.progress.currentFileBytes = 0
                self.progress.currentFileTotalBytes = max(item.fileSize, 1)
                self.progress.statusMessage = "Copying to Mac (\(index + 1) of \(items.count))…"

                do {
                    let result = try await self.transferSingleItem(
                        item,
                        into: destDir,
                        cancelGroup: batchToken.id,
                        isCancelled: { batchToken.isCancelled }
                    ) { sent, total in
                        Task { @MainActor [weak self] in
                            guard let self, activeFileIndex == fileIdx else { return }
                            self.progress.currentFileBytes = sent
                            self.progress.currentFileTotalBytes = max(total, 1)
                            let totalBytes = baseCompletedBytes + sent
                            self.progress.totalBytesTransferred = totalBytes
                            let elapsed = max(Date().timeIntervalSince(startTime), 0.1)
                            self.progress.speedMBps = (Double(totalBytes) / 1_048_576.0) / elapsed
                        }
                    }

                    activeFileIndex = -1
                    if result.skippedAsDuplicate {
                        self.progress.skippedDuplicates += 1
                    } else {
                        cumulativeCompletedBytes += item.fileSize
                        self.progress.totalBytesTransferred = cumulativeCompletedBytes
                        self.recordImportedItem(item, finalURL: result.finalURL)
                    }
                    // Populate crisp native AVAsset / QuickLook preview right after copying
                    let copiedURL = result.finalURL
                    let copiedItem = item
                    Task { [weak self] in
                        let thumb = await LocalMediaThumbnailer.generateThumbnail(for: copiedURL, isVideo: copiedItem.kind == .video)
                        let dur = copiedItem.kind == .video ? await LocalMediaThumbnailer.extractVideoDuration(for: copiedURL) : nil
                        if let thumb { self?.storeThumbnail(thumb, for: copiedItem.id) }
                        if let dur { self?.videoDurations[copiedItem.id] = dur }
                    }
                    self.progress.completedFiles += 1
                } catch {
                    activeFileIndex = -1
                    if batchToken.isCancelled || self.cancelRequested || Task.isCancelled { break }
                    self.progress.failedFiles += 1
                    self.progress.completedFiles += 1
                }
            }

            let cancelled = batchToken.isCancelled || self.cancelRequested || Task.isCancelled
            let copied = self.progress.completedFiles - self.progress.skippedDuplicates - self.progress.failedFiles
            let skipped = self.progress.skippedDuplicates
            let failed = self.progress.failedFiles

            self.progress.isTransferring = false
            self.progress.speedMBps = 0
            self.flushDeferredThumbnails()

            if cancelled {
                self.bannerNotice = "Copy cancelled safely — partial files cleaned up; originals remain untouched on your phone."
            } else {
                var parts: [String] = ["Copied \(max(0, copied)) file(s) to Mac"]
                if skipped > 0 { parts.append("\(skipped) exact duplicate(s) skipped") }
                if failed > 0 { parts.append("\(failed) failed") }
                parts.append("originals untouched on phone")
                self.bannerNotice = parts.joined(separator: " • ")
            }

            self.syncSharedCatalogToFinder()
        }
    }

    private func transferSingleItem(
        _ item: MediaItem,
        into destDir: URL,
        policy: DuplicateResolutionPolicy? = nil,
        cancelGroup: UUID? = nil,
        isCancelled: @escaping () -> Bool = { false },
        progressHandler: @escaping (Int64, Int64) -> Void
    ) async throws -> (finalURL: URL, skippedAsDuplicate: Bool) {
        let effectivePolicy = policy ?? duplicatePolicy
        switch item.source {
        case .iPhone:
            return try await iPhoneManager.downloadItem(
                item,
                to: destDir,
                policy: effectivePolicy,
                isCancelled: isCancelled,
                progressHandler: progressHandler
            )
        case .androidADB, .androidMTP:
            return try await androidManager.downloadItem(
                item,
                to: destDir,
                policy: effectivePolicy,
                cancelGroup: cancelGroup,
                isCancelled: isCancelled,
                progressHandler: progressHandler
            )
        }
    }

    // MARK: - Finder Sidebar Integration

    private func registerFileProviderDomain() {
        let domain = fileProviderDomain
        Task { [weak self] in
            // Sequentially remove legacy domains (`usb`, `v4`) with `.removeAll` FIRST so any
            // pre-v6 non-evictable cached files are reclaimed and the new `v6` domain gets the
            // clean "Corded" sidebar slot with zero naming collisions.
            for legacyID in SharedConstants.legacyFileProviderDomainIdentifiers {
                let legacyDomain = NSFileProviderDomain(
                    identifier: NSFileProviderDomainIdentifier(legacyID),
                    displayName: SharedConstants.fileProviderDomainDisplayName
                )
                let _: Error? = await withCheckedContinuation { cont in
                    NSFileProviderManager.remove(legacyDomain, mode: .removeAll) { _, error in
                        cont.resume(returning: error)
                    }
                }
            }

            let addError: Error? = await withCheckedContinuation { cont in
                NSFileProviderManager.add(domain) { error in
                    cont.resume(returning: error)
                }
            }

            guard let self else { return }
            if let addError {
                let msg = addError.localizedDescription
                if msg.lowercased().contains("exists") {
                    self.finderDomainStatus = "Active in Finder Sidebar"
                } else {
                    self.finderDomainStatus = "Ready (Enable in Finder Extensions)"
                }
            } else {
                self.finderDomainStatus = "Active in Finder Sidebar"
            }
            self.signalFinderDomainRefresh()
            await self.refreshFinderCacheMetrics()
        }
    }

    private func recordImportedItem(_ item: MediaItem, finalURL: URL) {
        // Keep lightweight in-memory metadata only — never hard-link or copy files into a hidden
        // mirror folder, so deleting copied files on Mac always reclaims disk space immediately.
        let record = SharedMediaRecord(
            id: "imported-\(UUID().uuidString)",
            deviceID: item.deviceID,
            filename: finalURL.lastPathComponent,
            kind: item.kind,
            fileSize: item.fileSize,
            creationDate: Date(),
            localRelativePath: nil
        )
        importedRecords.insert(record, at: 0)
        if importedRecords.count > 200 {
            importedRecords = Array(importedRecords.prefix(200))
        }
    }

    // MARK: - Finder Cache Inspection & One-Click Eviction

    private var fileProviderDomain: NSFileProviderDomain {
        NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(SharedConstants.fileProviderDomainIdentifier),
            displayName: SharedConstants.fileProviderDomainDisplayName
        )
    }

    func refreshFinderCacheMetrics() async {
        let domain = fileProviderDomain
        let (materializedItems, stagingBytes) = await Task.detached(priority: .utility) { () -> ([(NSFileProviderItemIdentifier, Int64)], Int64) in
            let materialized = await Self.collectMaterializedFiles(for: domain)
            let localBytes = Self.measureBridgeCacheBytes()
            return (materialized, localBytes)
        }.value

        let materializedBytes = materializedItems.reduce(Int64(0)) { $0 + $1.1 }
        let totalBytes = materializedBytes + stagingBytes
        finderCachedItemCount = materializedItems.count
        finderCachedBytes = totalBytes

        if materializedItems.isEmpty && stagingBytes == 0 {
            finderCacheSummary = "0 KB cached"
        } else {
            let formatted = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            if materializedItems.count > 0 {
                let noun = materializedItems.count == 1 ? "file" : "files"
                finderCacheSummary = "\(formatted) • \(materializedItems.count) cached \(noun)"
            } else {
                finderCacheSummary = "\(formatted) staging data"
            }
        }
    }

    func clearFinderCache() {
        guard !isClearingFinderCache else { return }
        isClearingFinderCache = true
        finderCacheActionMessage = nil

        let domain = fileProviderDomain
        let skipActiveBridgePurge = isProcessingFinderPull
        Task { [weak self] in
            guard let self else { return }
            let beforeBytes = self.finderCachedBytes

            let result = await Task.detached(priority: .userInitiated) { () -> (evicted: Int, busy: Int, resetDomain: Bool, clearedBridgeBytes: Int64) in
                let clearedBridgeBytes = skipActiveBridgePurge ? 0 : Self.purgeBridgeCacheDirectories()
                guard let manager = NSFileProviderManager(for: domain) else {
                    return (0, 0, false, clearedBridgeBytes)
                }

                let materialized = await Self.collectMaterializedFiles(for: domain)
                var evictedCount = 0
                var busyCount = 0
                var nonEvictableCount = 0

                for (itemID, _) in materialized {
                    let err: Error? = await withCheckedContinuation { cont in
                        manager.evictItem(identifier: itemID) { error in
                            cont.resume(returning: error)
                        }
                    }
                    if err == nil {
                        evictedCount += 1
                    } else if let nsErr = err as NSError? {
                        if nsErr.domain == NSPOSIXErrorDomain && nsErr.code == Int(EBUSY) {
                            busyCount += 1
                        } else if nsErr.domain == NSFileProviderErrorDomain &&
                                    nsErr.code == NSFileProviderError.noSuchItem.rawValue {
                            // Item was already auto-evicted before our call; do not trigger domain reset
                            evictedCount += 1
                        } else if nsErr.domain == NSFileProviderErrorDomain &&
                                    (nsErr.code == NSFileProviderError.nonEvictable.rawValue ||
                                     nsErr.code == NSFileProviderError.nonEvictableChildren.rawValue ||
                                     nsErr.code == NSFileProviderError.unsyncedEdits.rawValue) {
                            nonEvictableCount += 1
                        } else {
                            nonEvictableCount += 1
                        }
                    }
                }

                // Best-effort recursive domain sweep for any remaining materialized items
                let _: Error? = await withCheckedContinuation { cont in
                    manager.evictItem(identifier: .rootContainer) { error in
                        cont.resume(returning: error)
                    }
                }

                // If any stuck/legacy item refused normal eviction (`nonEvictable`), cleanly reset
                // the domain with `.removeAll` and immediately re-add it so disk space is guaranteed reclaimed.
                var didResetDomain = false
                if nonEvictableCount > 0 {
                    let _: Error? = await withCheckedContinuation { cont in
                        NSFileProviderManager.remove(domain, mode: .removeAll) { _, error in
                            cont.resume(returning: error)
                        }
                    }
                    let addErr: Error? = await withCheckedContinuation { cont in
                        NSFileProviderManager.add(domain) { error in
                            cont.resume(returning: error)
                        }
                    }
                    didResetDomain = (addErr == nil)
                    if didResetDomain {
                        evictedCount += nonEvictableCount
                    }
                }

                return (evictedCount, busyCount, didResetDomain, clearedBridgeBytes)
            }.value

            if result.resetDomain {
                self.signalFinderDomainRefresh()
            }
            await self.refreshFinderCacheMetrics()
            self.isClearingFinderCache = false

            let reclaimed = max(Int64(0), beforeBytes - self.finderCachedBytes) + (beforeBytes == 0 ? result.clearedBridgeBytes : 0)
            if result.busy > 0 {
                let evictedNote = result.evicted > 0 ? "Evicted \(result.evicted) file(s); " : ""
                self.finderCacheActionMessage = "\(evictedNote)\(result.busy) file(s) currently open in another app."
            } else if result.evicted > 0 || reclaimed > 0 {
                let freedBytes = max(reclaimed, result.clearedBridgeBytes)
                if freedBytes > 0 {
                    let sizeStr = ByteCountFormatter.string(fromByteCount: freedBytes, countStyle: .file)
                    self.finderCacheActionMessage = "Cleared \(sizeStr) from Finder cache."
                } else {
                    self.finderCacheActionMessage = "Cleared \(result.evicted) cached file(s) from Finder."
                }
            } else {
                self.finderCacheActionMessage = "Finder cache is already clean."
            }
        }
    }

    private func purgeBridgeStagingAndLegacyMirror() {
        Task.detached(priority: .utility) {
            _ = Self.purgeBridgeCacheDirectories()
        }
    }

    private nonisolated static func measureBridgeCacheBytes() -> Int64 {
        let dirs = [
            SharedConstants.finderStagingDirectoryURL,
            SharedConstants.existingLegacyMirrorDirectoryURL
        ].compactMap { $0 }

        var total: Int64 = 0
        let fm = FileManager.default
        for dir in dirs {
            guard let enumerator = fm.enumerator(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for case let fileURL as URL in enumerator {
                if let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                   vals.isRegularFile == true,
                   let size = vals.fileSize {
                    total += Int64(size)
                }
            }
        }
        return total
    }

    @discardableResult
    private nonisolated static func purgeBridgeCacheDirectories() -> Int64 {
        let freed = measureBridgeCacheBytes()
        let dirs = [
            SharedConstants.finderStagingDirectoryURL,
            SharedConstants.finderRequestsDirectoryURL,
            SharedConstants.finderResponsesDirectoryURL
        ].compactMap { $0 }

        let fm = FileManager.default
        for dir in dirs {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for itemURL in items {
                try? fm.removeItem(at: itemURL)
            }
        }
        if let legacyMirror = SharedConstants.existingLegacyMirrorDirectoryURL {
            try? fm.removeItem(at: legacyMirror)
        }
        return freed
    }

    private nonisolated static func collectMaterializedFiles(for domain: NSFileProviderDomain) async -> [(NSFileProviderItemIdentifier, Int64)] {
        guard let manager = NSFileProviderManager(for: domain) else { return [] }
        let enumerator = manager.enumeratorForMaterializedItems()
        let rawItems: [(NSFileProviderItemIdentifier, Int64)] = await withCheckedContinuation { continuation in
            let collector = MaterializedItemsCollector(enumerator: enumerator) { items in
                continuation.resume(returning: items)
            }
            collector.start()
        }

        // `enumeratorForMaterializedItems()` returns lightweight stubs whose `documentSize` is often nil.
        // Resolve accurate disk sizes from the shared catalog or `getUserVisibleURL` (pure stat, no download).
        let catalogSizes = buildCatalogSizeMap()
        var resolved: [(NSFileProviderItemIdentifier, Int64)] = []
        resolved.reserveCapacity(rawItems.count)

        for (itemID, reportedSize) in rawItems {
            var byteSize = reportedSize
            if byteSize <= 0, let catSize = catalogSizes[itemID.rawValue] {
                byteSize = catSize
            }
            if byteSize <= 0 {
                byteSize = await allocatedDiskSize(for: itemID, manager: manager)
            }
            resolved.append((itemID, byteSize))
        }
        return resolved
    }

    private nonisolated static func buildCatalogSizeMap() -> [String: Int64] {
        let snapshot = SharedCatalogStore.load()
        var map: [String: Int64] = [:]
        map.reserveCapacity(snapshot.mediaItems.count)
        for rec in snapshot.mediaItems {
            var folder = rec.folderPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if folder.hasPrefix("sdcard/") {
                folder = String(folder.dropFirst("sdcard/".count))
            } else if folder == "sdcard" {
                folder = ""
            } else if folder.hasPrefix("storage/emulated/0/") {
                folder = String(folder.dropFirst("storage/emulated/0/".count))
            }
            let safeName = SafeFileTransfer.sanitizeFilename(rec.filename)
            let relPath = folder.isEmpty ? safeName : "\(folder)/\(safeName)"
            let b64 = Data(relPath.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            map["file:\(b64)"] = rec.fileSize
        }
        return map
    }

    private nonisolated static func allocatedDiskSize(
        for itemID: NSFileProviderItemIdentifier,
        manager: NSFileProviderManager
    ) async -> Int64 {
        await withCheckedContinuation { cont in
            manager.getUserVisibleURL(for: itemID) { url, _ in
                guard let url else {
                    cont.resume(returning: 0)
                    return
                }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let vals = try? url.resourceValues(forKeys: [.fileAllocatedSizeKey, .totalFileAllocatedSizeKey, .fileSizeKey])
                let bytes = vals?.totalFileAllocatedSize ?? vals?.fileAllocatedSize ?? vals?.fileSize ?? 0
                cont.resume(returning: Int64(bytes))
            }
        }
    }

    private func startFinderRequestBridge() {
        finderRequestTask?.cancel()
        finderRequestTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.processPendingFinderPullRequests()
                if let guardMsg = SharedConstants.consumeFinderGuardNotice() {
                    self.bannerNotice = guardMsg
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    private func processPendingFinderPullRequests() async {
        guard let reqDir = SharedConstants.finderRequestsDirectoryURL,
              let respDir = SharedConstants.finderResponsesDirectoryURL,
              let stageDir = SharedConstants.finderStagingDirectoryURL else { return }

        guard let files = try? FileManager.default.contentsOfDirectory(
            at: reqDir,
            includingPropertiesForKeys: nil
        ), !files.isEmpty else { return }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder()

        isProcessingFinderPull = true
        defer { isProcessingFinderPull = false }

        for fileURL in files where fileURL.pathExtension == "json" {
            guard let data = try? Data(contentsOf: fileURL),
                  let req = try? decoder.decode(FinderPullRequest.self, from: data) else {
                try? FileManager.default.removeItem(at: fileURL)
                continue
            }
            // Remove request immediately so we never process it twice
            try? FileManager.default.removeItem(at: fileURL)

            let respURL = respDir.appendingPathComponent("\(req.requestID).json", isDirectory: false)
            guard let mediaItem = findCachedMediaItem(id: req.itemID) else {
                let errResp = FinderPullResponse(
                    requestID: req.requestID,
                    stagedFilename: nil,
                    errorMessage: "Requested file is no longer available on the connected phone."
                )
                if let respData = try? encoder.encode(errResp) {
                    try? respData.write(to: respURL, options: .atomic)
                }
                continue
            }

            let finderPullToken = TransferCancelToken()
            let cancelMarkerURL = reqDir.appendingPathComponent("\(req.requestID).cancel", isDirectory: false)
            let isBridgePullCancelled: () -> Bool = {
                if finderPullToken.isCancelled { return true }
                if FileManager.default.fileExists(atPath: cancelMarkerURL.path) {
                    finderPullToken.cancel()
                    return true
                }
                return false
            }
            defer { try? FileManager.default.removeItem(at: cancelMarkerURL) }

            do {
                let result: (finalURL: URL, skippedAsDuplicate: Bool)
                do {
                    result = try await transferSingleItem(
                        mediaItem,
                        into: stageDir,
                        policy: .alwaysRename,
                        cancelGroup: finderPullToken.id,
                        isCancelled: isBridgePullCancelled
                    ) { _, _ in }
                } catch AndroidTransferError.adbCommandFailed {
                    if isBridgePullCancelled() { throw CocoaError(.userCancelled) }
                    // Brief one-shot retry if ADB's local sync pipe was resetting right after a batch cancel
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    result = try await transferSingleItem(
                        mediaItem,
                        into: stageDir,
                        policy: .alwaysRename,
                        cancelGroup: finderPullToken.id,
                        isCancelled: isBridgePullCancelled
                    ) { _, _ in }
                }
                if isBridgePullCancelled() {
                    try? FileManager.default.removeItem(at: result.finalURL)
                    continue
                }
                let okResp = FinderPullResponse(
                    requestID: req.requestID,
                    stagedFilename: result.finalURL.lastPathComponent,
                    errorMessage: nil
                )
                if let respData = try? encoder.encode(okResp) {
                    try? respData.write(to: respURL, options: .atomic)
                }
            } catch {
                if isBridgePullCancelled() {
                    continue
                }
                let errResp = FinderPullResponse(
                    requestID: req.requestID,
                    stagedFilename: nil,
                    errorMessage: error.localizedDescription
                )
                if let respData = try? encoder.encode(errResp) {
                    try? respData.write(to: respURL, options: .atomic)
                }
            }
        }
        // Clean up any orphaned `.cancel` markers older than 60s
        for fileURL in files where fileURL.pathExtension == "cancel" {
            if let mod = (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.modificationDate] as? Date,
               Date().timeIntervalSince(mod) > 60.0 {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    private func findCachedMediaItem(id: String) -> MediaItem? {
        if let hit = mediaByID[id] {
            return hit
        }
        for list in mediaCacheByDevice.values {
            if let found = list.first(where: { $0.id == id }) {
                return found
            }
        }
        return mediaItems.first(where: { $0.id == id })
    }

    private nonisolated static func relativeFolderPath(for item: MediaItem) -> String {
        if let remotePath = item.remotePath {
            var dir = (remotePath as NSString).deletingLastPathComponent
            if dir.hasPrefix("/sdcard/") {
                dir = String(dir.dropFirst("/sdcard/".count))
            } else if dir.hasPrefix("/storage/emulated/0/") {
                dir = String(dir.dropFirst("/storage/emulated/0/".count))
            } else if dir.hasPrefix("/") {
                dir = String(dir.dropFirst())
            }
            if !dir.isEmpty {
                return dir
            }
        }
        return item.folderName.isEmpty ? "DCIM" : item.folderName
    }

    private func syncSharedCatalogToFinder() {
        // Capture lightweight copy-on-write value snapshots on @MainActor, then build records,
        // SHA-256 fingerprint, folder IDs, and JSON file on the serial `catalogWriteQueue`
        // so 50K+ libraries never stall the UI.
        let devicesSnapshot = devices
        let mediaCacheSnapshot = mediaCacheByDevice
        let importedSnapshot = importedRecords
        let destFolderName = destinationURL.lastPathComponent
        let isADBUnauthorized = adbState.isUnauthorized
        let syncState = catalogSyncState

        catalogWriteQueue.async {
            let summaries = devicesSnapshot.map { device in
                SharedDeviceSummary(
                    id: device.id,
                    name: device.name,
                    model: device.model,
                    kind: device.kind,
                    transport: device.transport,
                    itemCount: mediaCacheSnapshot[device.id]?.count ?? 0
                )
            }

            let multiDevice = devicesSnapshot.count > 1
            var sharedMedia: [SharedMediaRecord] = []
            let totalCount = devicesSnapshot.reduce(0) { $0 + (mediaCacheSnapshot[$1.id]?.count ?? 0) }
            sharedMedia.reserveCapacity(totalCount)

            for device in devicesSnapshot {
                let items = mediaCacheSnapshot[device.id] ?? []
                let devicePrefix = multiDevice ? SafeFileTransfer.sanitizeFilename(device.name) : nil
                for item in items {
                    let baseFolder = Self.relativeFolderPath(for: item)
                    let finalFolder = devicePrefix.map { "\($0)/\(baseFolder)" } ?? baseFolder
                    sharedMedia.append(SharedMediaRecord(
                        id: item.id,
                        deviceID: item.deviceID,
                        filename: item.sanitizedFilename,
                        kind: item.kind,
                        fileSize: item.fileSize,
                        creationDate: item.creationDate,
                        localRelativePath: nil,
                        folderPath: finalFolder
                    ))
                }
            }

            var fpHasher = SHA256()
            for summary in summaries {
                fpHasher.update(data: Data("\(summary.id):\(summary.kind.rawValue):\(summary.itemCount):\(summary.transport.rawValue)\n".utf8))
            }
            fpHasher.update(data: Data("unauth=\(isADBUnauthorized)|dest=\(destFolderName)\n".utf8))
            for rec in sharedMedia {
                fpHasher.update(data: Data("\(rec.id)|\(rec.folderPath)|\(rec.fileSize)\n".utf8))
            }
            let fingerprint = fpHasher.finalize().map { String(format: "%02x", $0) }.joined()

            guard fingerprint != syncState.lastSyncedFingerprint else { return }
            syncState.lastSyncedFingerprint = fingerprint

            let snapshot = SharedCatalogSnapshot(
                updatedAt: Date(),
                destinationFolderName: destFolderName,
                devices: summaries,
                mediaItems: sharedMedia,
                importedItems: importedSnapshot,
                hostAppActive: true,
                adbUnauthorized: isADBUnauthorized
            )

            var currentFolderIDs = Set<String>()
            for rec in sharedMedia {
                let folder = SharedCatalogStore.normalizeFolderPath(rec.folderPath)
                guard !folder.isEmpty else { continue }
                let parts = folder.split(separator: "/").map(String.init)
                var current = ""
                for part in parts {
                    current = current.isEmpty ? part : "\(current)/\(part)"
                    let b64 = Data(current.utf8).base64EncodedString()
                        .replacingOccurrences(of: "+", with: "-")
                        .replacingOccurrences(of: "/", with: "_")
                        .replacingOccurrences(of: "=", with: "")
                    currentFolderIDs.insert("dir:\(b64)")
                }
            }
            let allToSignal = currentFolderIDs.union(syncState.lastSignaledFolderIDs)
            syncState.lastSignaledFolderIDs = currentFolderIDs

            SharedCatalogStore.save(snapshot)
            Self.signalFinderDomain(folderIDs: allToSignal)
        }
    }

    private func signalFinderDomainRefresh() {
        let syncState = catalogSyncState
        catalogWriteQueue.async {
            Self.signalFinderDomain(folderIDs: syncState.lastSignaledFolderIDs)
        }
    }

    private nonisolated static func signalFinderDomain(folderIDs: Set<String>) {
        let domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(SharedConstants.fileProviderDomainIdentifier),
            displayName: SharedConstants.fileProviderDomainDisplayName
        )
        if let manager = NSFileProviderManager(for: domain) {
            manager.signalEnumerator(for: .rootContainer) { _ in }
            manager.signalEnumerator(for: .workingSet) { _ in }
            for folderID in folderIDs {
                manager.signalEnumerator(for: NSFileProviderItemIdentifier(folderID)) { _ in }
            }
        }
    }
}

/// Paginating observer for `NSFileProviderManager.enumeratorForMaterializedItems()`.
private final class MaterializedItemsCollector: NSObject, NSFileProviderEnumerationObserver {
    private let enumerator: any NSFileProviderEnumerator
    private var completion: (([(NSFileProviderItemIdentifier, Int64)]) -> Void)?
    private var collected: [(NSFileProviderItemIdentifier, Int64)] = []
    private var retainedSelf: MaterializedItemsCollector?

    init(
        enumerator: any NSFileProviderEnumerator,
        completion: @escaping ([(NSFileProviderItemIdentifier, Int64)]) -> Void
    ) {
        self.enumerator = enumerator
        self.completion = completion
        super.init()
    }

    func start() {
        retainedSelf = self
        enumerator.enumerateItems(for: self, startingAt: NSFileProviderPage(Data()))
    }

    func didEnumerate(_ updatedItems: [any NSFileProviderItemProtocol]) {
        for item in updatedItems {
            let rawID = item.itemIdentifier.rawValue
            // Only count actual phone files (`file:...`), never folders (`dir:...`) or root stubs
            guard rawID.hasPrefix("file:") else { continue }
            let size = item.documentSize??.int64Value ?? 0
            collected.append((item.itemIdentifier, size))
        }
    }

    func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        if let nextPage, !nextPage.rawValue.isEmpty {
            enumerator.enumerateItems(for: self, startingAt: nextPage)
        } else {
            finish()
        }
    }

    func finishEnumeratingWithError(_ error: any Error) {
        finish()
    }

    private func finish() {
        enumerator.invalidate()
        let cb = completion
        completion = nil
        cb?(collected)
        retainedSelf = nil
    }
}
