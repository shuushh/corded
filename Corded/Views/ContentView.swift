import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @ObservedObject var coordinator: TransferCoordinator

    @State private var isSearchExpanded = false
    @State private var showSettingsPopover = false
    @State private var expandedYears: Set<Int> = []
    @State private var expandedMonths: Set<String> = []
    @State private var seededAccordionDeviceID: String?
    @Environment(\.colorScheme) private var scheme

    private let gridColumns = [
        GridItem(.adaptive(minimum: 168, maximum: 228), spacing: 12)
    ]

    var body: some View {
        GeometryReader { windowGeo in
            ZStack {
                // Subtle native macOS frosted canvas
                VisualEffectView(material: .underWindowBackground, blendingMode: .behindWindow)
                    .ignoresSafeArea()

                VStack(spacing: 0) {
                    // Custom translucent Hero Device Strip constrained strictly to window width
                    HeroDeviceStripView(
                        coordinator: coordinator,
                        isSearchExpanded: $isSearchExpanded,
                        showSettingsPopover: $showSettingsPopover,
                        availableWidth: windowGeo.size.width
                    )

                    // Inline ADB Setup Card (shown when requested and ADB isn't authorized yet, hidden while browsing iPhone)
                    if coordinator.showADBSetupCard,
                       !coordinator.adbState.isAuthorized,
                       coordinator.selectedDevice?.kind != .iPhone {
                        ADBSetupCardView(
                            adbState: coordinator.adbState,
                            onDismiss: { coordinator.dismissADBSetupCard() }
                        )
                        .padding(.horizontal, 22)
                        .padding(.top, 14)
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    // Subtle inline status notice (transfer summary / USB lock warning)
                    if let notice = coordinator.bannerNotice {
                        noticeStrip(notice)
                            .padding(.horizontal, 22)
                            .padding(.top, 12)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }

                    // Main Timeline Media Canvas
                    mediaCanvas
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    // Docked full-width macOS Footer Bar (destination folder + Copy to Mac actions)
                    FloatingActionPillView(coordinator: coordinator)
                }
                .frame(width: windowGeo.size.width, height: windowGeo.size.height, alignment: .top)
                .animation(.snappy(duration: 0.22), value: coordinator.showADBSetupCard)
                .animation(.snappy(duration: 0.22), value: coordinator.bannerNotice)
            }
            .frame(width: windowGeo.size.width, height: windowGeo.size.height)
            .onAppear {
                seedDefaultAccordionIfNeeded()
            }
            .onChange(of: coordinator.selectedDeviceID) { _, _ in
                seededAccordionDeviceID = nil
                expandedYears.removeAll()
                expandedMonths.removeAll()
                seedDefaultAccordionIfNeeded()
            }
            .onChange(of: coordinator.yearGroups.map(\.id)) { _, _ in
                seedDefaultAccordionIfNeeded()
            }
            .onChange(of: coordinator.groupingMode) { _, _ in
                seedDefaultAccordionIfNeeded()
            }
        }
    }

    private func seedDefaultAccordionIfNeeded() {
        guard coordinator.groupingMode != .none,
              !coordinator.yearGroups.isEmpty else { return }
        let currentDeviceKey = coordinator.selectedDeviceID ?? "__default__"
        guard seededAccordionDeviceID != currentDeviceKey else { return }
        guard let newestYear = coordinator.yearGroups.max(by: { $0.year < $1.year }) else { return }
        seededAccordionDeviceID = currentDeviceKey
        expandedYears = [newestYear.year]
        if let newestMonth = newestYear.months.max(by: { $0.date < $1.date }) {
            expandedMonths = [newestMonth.id]
        } else {
            expandedMonths = []
        }
    }

    private func toggleYearExpanded(_ year: Int) {
        withAnimation(.snappy(duration: 0.2)) {
            if expandedYears.contains(year) {
                expandedYears.remove(year)
            } else {
                expandedYears.insert(year)
            }
        }
    }

    private func toggleMonthExpanded(_ monthID: String) {
        withAnimation(.snappy(duration: 0.2)) {
            if expandedMonths.contains(monthID) {
                expandedMonths.remove(monthID)
            } else {
                expandedMonths.insert(monthID)
            }
        }
    }

    // MARK: - Media Canvas (Date-Grouped Timeline)

    @ViewBuilder
    private var mediaCanvas: some View {
        if coordinator.isRefreshingMedia && coordinator.mediaItems.isEmpty {
            VStack(spacing: 14) {
                ProgressView()
                    .controlSize(.regular)
                Text(coordinator.scanStatusText.isEmpty ? "Reading USB media timeline…" : coordinator.scanStatusText)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if coordinator.devices.isEmpty {
            emptyConnectHero
        } else if coordinator.filteredMediaItems.isEmpty {
            emptyMediaView
        } else {
            ScrollView {
                switch coordinator.groupingMode {
                case .yearAndMonth:
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        ForEach(coordinator.yearGroups) { yearGroup in
                            let isYearExpanded = expandedYears.contains(yearGroup.year)
                            yearBannerHeader(
                                for: yearGroup,
                                isPrimaryHeader: false,
                                isExpanded: isYearExpanded,
                                onToggleExpand: { toggleYearExpanded(yearGroup.year) }
                            )
                            .padding(.horizontal, 24)
                            .padding(.top, yearGroup.id == coordinator.yearGroups.first?.id ? 20 : 22)
                            .padding(.bottom, 8)

                            if isYearExpanded {
                                ForEach(yearGroup.months) { monthSection in
                                    let isMonthExpanded = expandedMonths.contains(monthSection.id)
                                    Section {
                                        if isMonthExpanded {
                                            if coordinator.subdivideByDay && !monthSection.days.isEmpty {
                                                LazyVStack(alignment: .leading, spacing: 18, pinnedViews: []) {
                                                    ForEach(monthSection.days) { daySection in
                                                        VStack(alignment: .leading, spacing: 9) {
                                                            daySubHeader(for: daySection)
                                                            mediaItemsCollection(daySection.items)
                                                        }
                                                    }
                                                }
                                                .padding(.horizontal, 24)
                                                .padding(.top, 8)
                                                .padding(.bottom, 22)
                                            } else {
                                                mediaItemsCollection(monthSection.items)
                                                    .padding(.horizontal, 24)
                                                    .padding(.top, 8)
                                                    .padding(.bottom, 22)
                                            }
                                        }
                                    } header: {
                                        monthHeader(
                                            for: monthSection,
                                            isExpanded: isMonthExpanded,
                                            onToggleExpand: { toggleMonthExpanded(monthSection.id) }
                                        )
                                        .padding(.horizontal, 24)
                                        .padding(.vertical, 8)
                                        .background {
                                            VisualEffectView(material: .underWindowBackground, blendingMode: .withinWindow)
                                                .overlay(alignment: .bottom) {
                                                    Rectangle()
                                                        .fill(PDTheme.hairline(scheme).opacity(0.45))
                                                        .frame(height: 0.5)
                                                }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(.bottom, 12)

                case .yearOnly:
                    LazyVStack(alignment: .leading, spacing: 20, pinnedViews: []) {
                        ForEach(coordinator.yearGroups) { yearGroup in
                            let isYearExpanded = expandedYears.contains(yearGroup.year)
                            VStack(alignment: .leading, spacing: 12) {
                                yearBannerHeader(
                                    for: yearGroup,
                                    isPrimaryHeader: true,
                                    isExpanded: isYearExpanded,
                                    onToggleExpand: { toggleYearExpanded(yearGroup.year) }
                                )
                                if isYearExpanded {
                                    mediaItemsCollection(yearGroup.items)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 20)
                    .padding(.bottom, 24)

                case .none:
                    mediaItemsCollection(coordinator.filteredMediaItems)
                        .padding(.horizontal, 24)
                        .padding(.top, 20)
                        .padding(.bottom, 24)
                }
            }
        }
    }

    private func yearBannerHeader(
        for yearGroup: YearTimelineGroup,
        isPrimaryHeader: Bool,
        isExpanded: Bool,
        onToggleExpand: @escaping () -> Void
    ) -> some View {
        let selectedInGroup = coordinator.selectedCount(in: yearGroup.items)
        let allSelected = !yearGroup.items.isEmpty && selectedInGroup == yearGroup.items.count
        let partiallySelected = selectedInGroup > 0 && !allSelected

        return HStack(alignment: .center, spacing: 9) {
            Button(action: onToggleExpand) {
                HStack(alignment: .center, spacing: 9) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 14, height: 14)

                    Text(yearGroup.title)
                        .font(.system(size: isPrimaryHeader ? 18 : 20, weight: .bold).monospacedDigit())
                        .foregroundStyle(.primary)

                    Text("•")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.tertiary)

                    Text("\(yearGroup.items.count) \(yearGroup.items.count == 1 ? "item" : "items")")
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)

                    Text("•")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.tertiary)

                    Text(yearGroup.formattedTotalSize)
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)

                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isExpanded ? "Collapse \(yearGroup.title)" : "Expand \(yearGroup.title)")

            Button {
                coordinator.toggleSelection(for: yearGroup)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: allSelected ? "checkmark.circle.fill" : (partiallySelected ? "minus.circle.fill" : "calendar"))
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(
                        allSelected
                            ? "Deselect \(yearGroup.title)"
                            : (partiallySelected
                               ? "Select \(yearGroup.title) (\(selectedInGroup)/\(yearGroup.items.count))"
                               : "Select \(yearGroup.title)")
                    )
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                }
                .foregroundStyle((allSelected || partiallySelected) ? PDTheme.selectionRing : Color.primary.opacity(0.85))
                .padding(.horizontal, 11)
                .padding(.vertical, 4.5)
                .background(
                    Capsule()
                        .fill(
                            allSelected
                                ? PDTheme.selectionRing.opacity(0.16)
                                : (partiallySelected ? PDTheme.selectionRing.opacity(0.10) : PDTheme.pillSurface(scheme))
                        )
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            (allSelected || partiallySelected) ? PDTheme.selectionRing.opacity(0.42) : PDTheme.hairline(scheme),
                            lineWidth: 0.75
                        )
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(allSelected ? "Deselect all files from \(yearGroup.title)" : "Select all files from \(yearGroup.title) to copy to Mac")
        }
        .padding(.bottom, isPrimaryHeader ? 0 : 4)
        .overlay(alignment: .bottom) {
            if !isPrimaryHeader {
                Rectangle()
                    .fill(PDTheme.hairline(scheme))
                    .frame(height: 0.75)
            }
        }
    }

    @ViewBuilder
    private func mediaItemsCollection(_ items: [MediaItem]) -> some View {
        if coordinator.layoutMode == .grid {
            LazyVGrid(columns: gridColumns, spacing: 12) {
                ForEach(items) { item in
                    MediaGridItemView(
                        item: item,
                        thumbnail: coordinator.thumbnails[item.id],
                        durationText: coordinator.formattedDuration(for: item.id),
                        isSelected: coordinator.selectedItemIDs.contains(item.id),
                        onTap: { coordinator.toggleSelection(for: item) },
                        onAppearLoadThumbnail: { coordinator.loadThumbnailIfNeeded(for: item) },
                        onDragExport: { makeDragProvider(for: item) }
                    )
                }
            }
        } else {
            LazyVStack(spacing: 3) {
                ForEach(items) { item in
                    MediaListRowView(
                        item: item,
                        thumbnail: coordinator.thumbnails[item.id],
                        durationText: coordinator.formattedDuration(for: item.id),
                        isSelected: coordinator.selectedItemIDs.contains(item.id),
                        onTap: { coordinator.toggleSelection(for: item) },
                        onAppearLoadThumbnail: { coordinator.loadThumbnailIfNeeded(for: item) },
                        onDragExport: { makeDragProvider(for: item) }
                    )
                }
            }
        }
    }

    private func monthHeader(
        for section: TimelineSection,
        isExpanded: Bool,
        onToggleExpand: @escaping () -> Void
    ) -> some View {
        let selectedInSection = coordinator.selectedCount(in: section.items)
        let allSelected = !section.items.isEmpty && selectedInSection == section.items.count
        let partiallySelected = selectedInSection > 0 && !allSelected

        return HStack(alignment: .center, spacing: 8) {
            Button(action: onToggleExpand) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 12, height: 12)

                    Text(section.title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)

                    Text("•")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.tertiary)

                    Text("\(section.items.count) \(section.items.count == 1 ? "item" : "items")")
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)

                    Text("•")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.tertiary)

                    Text(section.formattedTotalSize)
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)

                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isExpanded ? "Collapse \(section.title)" : "Expand \(section.title)")

            Button {
                coordinator.toggleSelection(for: section)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: allSelected ? "checkmark.circle.fill" : (partiallySelected ? "minus.circle.fill" : "circle.dashed"))
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(
                        allSelected
                            ? "Deselect Month"
                            : (partiallySelected
                               ? "Select Month (\(selectedInSection)/\(section.items.count))"
                               : "Select Month")
                    )
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                }
                .foregroundStyle((allSelected || partiallySelected) ? PDTheme.selectionRing : Color.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(
                            allSelected
                                ? PDTheme.selectionRing.opacity(0.14)
                                : (partiallySelected ? PDTheme.selectionRing.opacity(0.09) : PDTheme.pillSurface(scheme))
                        )
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            (allSelected || partiallySelected) ? PDTheme.selectionRing.opacity(0.35) : PDTheme.hairline(scheme),
                            lineWidth: 0.75
                        )
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(allSelected ? "Deselect all files from \(section.title)" : "Select all files from \(section.title) to copy to Mac")
        }
    }

    private func daySubHeader(for daySection: TimelineDaySection) -> some View {
        let allSelected = coordinator.isDayFullySelected(daySection)
        return HStack(alignment: .center, spacing: 7) {
            Text(daySection.title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.secondary)

            Text("•")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.quaternary)

            Text("\(daySection.items.count) \(daySection.items.count == 1 ? "item" : "items")")
                .font(.system(size: 11, weight: .regular).monospacedDigit())
                .foregroundStyle(.tertiary)

            Rectangle()
                .fill(PDTheme.hairline(scheme).opacity(0.45))
                .frame(height: 0.5)

            Button {
                coordinator.toggleSelection(for: daySection)
            } label: {
                HStack(spacing: 3.5) {
                    Image(systemName: allSelected ? "checkmark.circle.fill" : "circle.dashed")
                        .font(.system(size: 9.5, weight: .medium))
                    Text(allSelected ? "Deselect" : "Select Day")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(allSelected ? PDTheme.selectionRing : Color.secondary.opacity(0.75))
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background {
                    if allSelected {
                        Capsule()
                            .fill(PDTheme.selectionRing.opacity(0.12))
                    }
                }
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(allSelected ? "Deselect all files from \(daySection.title)" : "Select all files from \(daySection.title)")
        }
        .padding(.top, 2)
    }

    // MARK: - Bespoke Empty States

    private var emptyConnectHero: some View {
        VStack(spacing: 22) {
            ZStack {
                Circle()
                    .fill(PDTheme.selectionRing.opacity(scheme == .dark ? 0.10 : 0.12))
                    .frame(width: 84, height: 84)
                Circle()
                    .strokeBorder(PDTheme.selectionRing.opacity(0.28), lineWidth: 1)
                    .frame(width: 84, height: 84)
                Image(systemName: "iphone.and.arrow.forward")
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(PDTheme.selectionRing)
            }

            VStack(spacing: 6) {
                Text("Plug In Your iPhone or Android")
                    .font(.system(size: 20, weight: .semibold))
                Text("Fast wired USB copying to your Mac. Completely offline—originals always stay safely untouched on your phone.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
            }

            HStack(spacing: 12) {
                capabilityChip(icon: "iphone", title: "iPhone USB", subtitle: "Native ImageCaptureCore", tint: PDTheme.iPhoneUSB)
                capabilityChip(icon: "bolt.fill", title: "ADB Turbo", subtitle: "Peak USB-C throughput", tint: PDTheme.adbTurbo)
                capabilityChip(icon: "cable.connector", title: "MTP Fallback", subtitle: "Instant plug-and-play", tint: PDTheme.mtpNeutral)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }

    private func capabilityChip(icon: String, title: String, subtitle: String, tint: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PDTheme.cardSurface(scheme)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(PDTheme.hairline(scheme), lineWidth: 0.75))
    }

    private var emptyMediaView: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(.secondary)
            if !coordinator.searchText.isEmpty || coordinator.filter != .all {
                Text("No Matching Photos or Videos")
                    .font(.system(size: 16, weight: .semibold))
                Text("No items match your current search or filter.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                Button("Clear Search & Filters") {
                    coordinator.clearSearchAndFilters()
                }
                .controlSize(.small)
                .padding(.top, 4)
            } else if coordinator.selectedDevice?.isLockedOrPasscodeRequired == true {
                Text("Unlock Your iPhone & Tap \"Trust\"")
                    .font(.system(size: 16, weight: .semibold))
                Text("Your photos and videos will stream into the timeline automatically once unlocked.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                Button("Refresh iPhone") {
                    coordinator.refreshAllDevices()
                }
                .controlSize(.small)
                .padding(.top, 4)
            } else if let dev = coordinator.selectedDevice, dev.kind == .iPhone {
                if dev.iCloudPhotosEnabled {
                    Text("No Local USB Photos Available on iPhone")
                        .font(.system(size: 16, weight: .semibold))
                    Text("Make sure your iPhone is unlocked and you tapped \"Trust This Computer\" (check Finder if no prompt appeared). If iCloud Photos \"Optimize iPhone Storage\" is enabled, iOS only exposes locally stored originals over USB.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 460)
                } else {
                    Text("No Photos or Videos Found on iPhone")
                        .font(.system(size: 16, weight: .semibold))
                    Text("Make sure your iPhone is unlocked and you tapped \"Trust This Computer\" when prompted, then click Refresh.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 440)
                }
                Button("Refresh iPhone") {
                    coordinator.refreshAllDevices()
                }
                .controlSize(.small)
                .padding(.top, 4)
            } else {
                Text("No Matching Photos or Videos")
                    .font(.system(size: 16, weight: .semibold))
                Text("Try unlocking your Android phone and selecting \"File Transfer\" in the USB notification, then click Refresh.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func noticeStrip(_ text: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: "sparkles")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(PDTheme.selectionRing)
            Text(text)
                .font(.system(size: 12, weight: .medium))
            Spacer()
            Button {
                coordinator.bannerNotice = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 8.5)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(PDTheme.cardSurface(scheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(PDTheme.selectionRing.opacity(0.28), lineWidth: 0.75)
        )
    }

    private func makeDragProvider(for item: MediaItem) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = item.sanitizedFilename
        let ext = (item.sanitizedFilename as NSString).pathExtension.lowercased()
        let contentType: UTType
        if !ext.isEmpty, let specific = UTType(filenameExtension: ext) {
            contentType = specific
        } else {
            contentType = item.kind == .video ? .movie : .image
        }
        provider.registerFileRepresentation(
            forTypeIdentifier: contentType.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            let progress = Progress(totalUnitCount: max(item.fileSize, 1))
            Task { @MainActor in
                do {
                    let url = try await coordinator.exportSingleItemForDrag(item)
                    progress.completedUnitCount = progress.totalUnitCount
                    completion(url, false, nil)
                } catch {
                    completion(nil, false, error)
                }
            }
            return progress
        }
        return provider
    }
}
