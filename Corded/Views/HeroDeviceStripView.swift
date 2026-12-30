import SwiftUI

struct HeroDeviceStripView: View {
    @ObservedObject var coordinator: TransferCoordinator
    @Binding var isSearchExpanded: Bool
    @Binding var showSettingsPopover: Bool
    let availableWidth: CGFloat

    @Environment(\.colorScheme) private var scheme
    @FocusState private var searchFocused: Bool
    @State private var showSupportPopover = false
    @AppStorage(MediaGroupingMode.subdivideByDayStorageKey) private var subdivideByDay: Bool = false

    var body: some View {
        let innerWidth = max(320, availableWidth - 40)
        Group {
            if availableWidth >= 1060 {
                wideSingleRowBar
            } else if availableWidth >= 820 {
                compactTwoRowBar(condensedUtility: false)
            } else {
                compactTwoRowBar(condensedUtility: true)
            }
        }
        .frame(width: innerWidth, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 11)
        .frame(width: availableWidth, alignment: .leading)
        .clipped()
        .background {
            ZStack {
                VisualEffectView(material: .headerView, blendingMode: .withinWindow)
                WindowHeaderInteractionView()
            }
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(PDTheme.hairline(scheme))
                    .frame(height: 0.75)
            }
        }
        .onAppear {
            if coordinator.subdivideByDay != subdivideByDay {
                coordinator.subdivideByDay = subdivideByDay
            }
        }
        .onChange(of: subdivideByDay) { _, newValue in
            withAnimation(.snappy(duration: 0.2)) {
                coordinator.subdivideByDay = newValue
            }
        }
    }

    // MARK: - Tier 1: Wide Single Balanced Row

    private var wideSingleRowBar: some View {
        HStack(spacing: 12) {
            deviceIdentityCluster(maxNameWidth: 180)

            if let device = coordinator.selectedDevice {
                Divider()
                    .frame(height: 20)
                    .opacity(0.45)

                storageAndCountCluster(for: device, compact: false)
            }

            Spacer(minLength: 14)

            if !isSearchExpanded {
                HStack(spacing: 7) {
                    filterCapsule
                    sortDropdown
                    groupingDropdown
                }
            }

            searchControl(fieldWidth: 165)
            utilityCluster(iconOnlySettings: false)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Tier 2 & 3: Clean Two-Row Responsive Layout

    private func compactTwoRowBar(condensedUtility: Bool) -> some View {
        VStack(spacing: 9) {
            // Row 1: Device identity + storage + utility icons
            HStack(spacing: 10) {
                deviceIdentityCluster(maxNameWidth: condensedUtility ? 120 : 180)

                if let device = coordinator.selectedDevice {
                    Divider()
                        .frame(height: 18)
                        .opacity(0.45)

                    storageAndCountCluster(for: device, compact: condensedUtility)
                }

                Spacer(minLength: 8)

                utilityCluster(iconOnlySettings: condensedUtility)
            }
            .frame(maxWidth: .infinity)

            // Row 2: Media browsing controls (Filter, Sort, Grouping, Search)
            HStack(spacing: 8) {
                filterCapsule
                sortDropdown
                groupingDropdown

                Spacer(minLength: 8)

                searchControl(fieldWidth: condensedUtility ? 130 : 175)
            }
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Device Identity

    @ViewBuilder
    private func deviceIdentityCluster(maxNameWidth: CGFloat) -> some View {
        if let device = coordinator.selectedDevice {
            HStack(spacing: 8) {
                if coordinator.devices.count > 1 {
                    Menu {
                        ForEach(coordinator.devices) { dev in
                            Button {
                                coordinator.selectDevice(dev)
                            } label: {
                                Label(dev.name, systemImage: dev.systemIconName)
                            }
                        }
                    } label: {
                        deviceLabel(device, showChevron: true, maxNameWidth: maxNameWidth)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                } else {
                    deviceLabel(device, showChevron: false, maxNameWidth: maxNameWidth)
                }

                transportPill(for: device)
                    .fixedSize()
            }
            .fixedSize()
        } else {
            HStack(spacing: 9) {
                Image(systemName: "cable.connector.horizontal")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(PDTheme.pillSurface(scheme)))

                VStack(alignment: .leading, spacing: 1) {
                    Text("Corded")
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                    Text("Connect iPhone or Android via USB")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .fixedSize()
        }
    }

    private func deviceLabel(_ device: ConnectedDevice, showChevron: Bool, maxNameWidth: CGFloat) -> some View {
        HStack(spacing: 7) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(PDTheme.pillSurface(scheme))
                    .frame(width: 26, height: 26)
                Image(systemName: device.systemIconName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(device.kind == .iPhone ? PDTheme.iPhoneUSB : .primary)
            }

            HStack(spacing: 4) {
                Text(device.name)
                    .font(.system(size: 13.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: maxNameWidth, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: true)
                if showChevron {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .fixedSize()
    }

    @ViewBuilder
    private func transportPill(for device: ConnectedDevice) -> some View {
        switch device.transport {
        case .adbTurbo:
            StatusGlowPill(label: "ADB Turbo", tint: PDTheme.adbTurbo, glowing: true)
        case .imageCapture:
            StatusGlowPill(
                label: device.isLockedOrPasscodeRequired ? "Unlock Phone" : "iPhone USB",
                tint: device.isLockedOrPasscodeRequired ? PDTheme.warningAmber : PDTheme.iPhoneUSB,
                glowing: true
            )
        case .mtpFallback:
            if let unauthSerial = coordinator.adbState.unauthorizedSerial,
               (device.serial == unauthSerial || coordinator.devices.filter({ $0.kind == .android }).count == 1) {
                StatusGlowPill(label: "Tap Allow", tint: PDTheme.warningAmber, glowing: true)
            } else if coordinator.adbState.isUnavailable {
                StatusGlowPill(label: "MTP (ADB N/A)", tint: PDTheme.warningAmber, glowing: false)
            } else {
                StatusGlowPill(label: "MTP", tint: PDTheme.mtpNeutral, glowing: false)
            }
        }
    }

    // MARK: - Compact Storage Bar & Item Count

    private func storageAndCountCluster(for device: ConnectedDevice, compact: Bool) -> some View {
        HStack(spacing: 12) {
            if let vol = device.storageVolumes.first {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text(ByteCountFormatter.string(fromByteCount: vol.freeBytes, countStyle: .file) + " free")
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if !compact {
                            Text("/ " + ByteCountFormatter.string(fromByteCount: vol.totalBytes, countStyle: .file))
                                .font(.system(size: 10.5).monospacedDigit())
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                    .fixedSize()

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.primary.opacity(scheme == .dark ? 0.12 : 0.10))
                            Capsule()
                                .fill(vol.usedFraction > 0.88 ? PDTheme.warningAmber : PDTheme.selectionRing)
                                .frame(width: max(4, geo.size.width * vol.usedFraction))
                        }
                    }
                    .frame(width: compact ? 80 : 112, height: 3.5)
                }
                .fixedSize()
                .help(device.storageVolumes.map(\.formattedSummary).joined(separator: "\n"))

                if device.storageVolumes.count > 1 {
                    Text("+\(device.storageVolumes.count - 1) SD")
                        .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(PDTheme.pillSurface(scheme)))
                        .overlay(Capsule().strokeBorder(PDTheme.hairline(scheme), lineWidth: 0.75))
                        .help(device.storageVolumes.map(\.formattedSummary).joined(separator: "\n"))
                }
            }

            HStack(spacing: 5) {
                if coordinator.isRefreshingMedia {
                    ProgressView()
                        .controlSize(.mini)
                }
                Text("\(coordinator.filteredMediaItems.count) items")
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .fixedSize()
        }
        .fixedSize()
    }

    // MARK: - Custom Glass Filter Capsule

    private var filterCapsule: some View {
        HStack(spacing: 2) {
            ForEach(MediaFilter.allCases) { item in
                let active = coordinator.filter == item
                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        coordinator.filter = item
                    }
                } label: {
                    Text(item.rawValue)
                        .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                        .lineLimit(1)
                        .fixedSize()
                        .foregroundStyle(active ? Color.primary : Color.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background {
                            if active {
                                Capsule()
                                    .fill(Color(nsColor: .controlBackgroundColor))
                                    .shadow(
                                        color: Color(nsColor: .shadowColor).opacity(scheme == .dark ? 0.30 : 0.12),
                                        radius: 2,
                                        y: 1
                                    )
                            }
                        }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2.5)
        .background(Capsule().fill(PDTheme.pillSurface(scheme)))
        .overlay(Capsule().strokeBorder(PDTheme.hairline(scheme), lineWidth: 0.75))
        .fixedSize()
    }

    // MARK: - Standard macOS Sort & Grouping Menus

    private var sortDropdown: some View {
        Menu {
            Section("Date") {
                sortMenuItem(.dateNewest)
                sortMenuItem(.dateOldest)
            }
            Section("Name") {
                sortMenuItem(.nameAscending)
                sortMenuItem(.nameDescending)
            }
            Section("Size") {
                sortMenuItem(.sizeLargest)
                sortMenuItem(.sizeSmallest)
            }
            Section("Kind") {
                sortMenuItem(.kind)
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 10.5, weight: .semibold))
                Text(coordinator.sortOption.shortLabel)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(.primary.opacity(0.88))
            .padding(.horizontal, 10)
            .padding(.vertical, 5.5)
            .background(Capsule().fill(PDTheme.pillSurface(scheme)))
            .overlay(Capsule().strokeBorder(PDTheme.hairline(scheme), lineWidth: 0.75))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Sort photos and videos")
    }

    private func sortMenuItem(_ option: MediaSortOption) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.18)) {
                coordinator.sortOption = option
            }
        } label: {
            HStack {
                Text(option.rawValue)
                if coordinator.sortOption == option {
                    Image(systemName: "checkmark")
                }
            }
        }
    }

    private var groupingModeBinding: Binding<MediaGroupingMode> {
        Binding(
            get: { coordinator.groupingMode },
            set: { newMode in
                withAnimation(.snappy(duration: 0.2)) {
                    coordinator.groupingMode = newMode
                }
            }
        )
    }

    private var subdivideByDayMenuBinding: Binding<Bool> {
        Binding(
            get: { coordinator.groupingMode == .yearAndMonth && subdivideByDay },
            set: { newValue in
                subdivideByDay = newValue
            }
        )
    }

    private var groupingDropdown: some View {
        let isGrouped = coordinator.groupingMode != .none
        let isDaySubdivisionActive = coordinator.groupingMode == .yearAndMonth && subdivideByDay

        return Menu {
            Picker("Group By", selection: groupingModeBinding) {
                ForEach(MediaGroupingMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()

            Divider()

            Toggle("Subdivide by Day", isOn: subdivideByDayMenuBinding)
                .disabled(coordinator.groupingMode != .yearAndMonth)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isDaySubdivisionActive ? "calendar.day.timeline.left" : "calendar")
                    .font(.system(size: 11, weight: .semibold))
                Text(coordinator.groupingMode.shortLabel)
                    .font(.system(size: 11.5, weight: isGrouped ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(isGrouped ? PDTheme.selectionRing : Color.primary.opacity(0.82))
            .padding(.horizontal, 10)
            .padding(.vertical, 5.5)
            .background(
                Capsule()
                    .fill(isGrouped
                          ? PDTheme.selectionRing.opacity(scheme == .dark ? 0.16 : 0.14)
                          : PDTheme.pillSurface(scheme))
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isGrouped ? PDTheme.selectionRing.opacity(0.45) : PDTheme.hairline(scheme),
                        lineWidth: 0.75
                    )
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(
            isDaySubdivisionActive
                ? "Grouped by Year & Month, subdivided by Day"
                : "Group files by Year & Month, Year, or None"
        )
    }

    // MARK: - Search & Right Utility Cluster

    @ViewBuilder
    private func searchControl(fieldWidth: CGFloat) -> some View {
        if isSearchExpanded {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("Search filenames…", text: $coordinator.searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .frame(width: fieldWidth)
                    .focused($searchFocused)
                    .onExitCommand {
                        coordinator.searchText = ""
                        withAnimation(.snappy(duration: 0.2)) { isSearchExpanded = false }
                    }
                Button {
                    coordinator.searchText = ""
                    withAnimation(.snappy(duration: 0.2)) { isSearchExpanded = false }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5.5)
            .background(Capsule().fill(PDTheme.pillSurface(scheme)))
            .overlay(Capsule().strokeBorder(PDTheme.strongHairline(scheme), lineWidth: 0.75))
            .fixedSize()
            .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .trailing)))
            .onAppear { searchFocused = true }
        } else {
            iconButton(systemName: "magnifyingglass", help: "Search Media") {
                withAnimation(.snappy(duration: 0.2)) {
                    isSearchExpanded = true
                }
            }
        }
    }

    private func utilityCluster(iconOnlySettings: Bool) -> some View {
        HStack(spacing: 6) {
            iconButton(
                systemName: coordinator.layoutMode == .grid ? "list.bullet" : "square.grid.2x2",
                help: coordinator.layoutMode == .grid ? "Switch to List View" : "Switch to Timeline Grid"
            ) {
                withAnimation(.snappy(duration: 0.2)) {
                    coordinator.layoutMode = coordinator.layoutMode == .grid ? .list : .grid
                }
            }

            iconButton(systemName: "arrow.clockwise", help: "Rescan USB Devices") {
                coordinator.refreshAllDevices()
            }
            .disabled(coordinator.isRefreshingMedia || coordinator.progress.isTransferring)
            .opacity((coordinator.isRefreshingMedia || coordinator.progress.isTransferring) ? 0.45 : 1.0)

            Button {
                showSettingsPopover.toggle()
            } label: {
                ZStack(alignment: .topTrailing) {
                    HStack(spacing: 5) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 12, weight: .medium))
                        if !iconOnlySettings {
                            Text("Settings")
                                .font(.system(size: 11.5, weight: .medium))
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, iconOnlySettings ? 8 : 10)
                    .padding(.vertical, 5.5)
                    .background(
                        Capsule()
                            .fill(showSettingsPopover
                                  ? PDTheme.selectionRing.opacity(scheme == .dark ? 0.22 : 0.16)
                                  : PDTheme.pillSurface(scheme))
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                showSettingsPopover ? PDTheme.selectionRing.opacity(0.45) : PDTheme.hairline(scheme),
                                lineWidth: 0.75
                            )
                    )

                    if coordinator.adbState.isUnauthorized {
                        Circle()
                            .fill(PDTheme.warningAmber)
                            .frame(width: 7, height: 7)
                            .offset(x: 1, y: -1)
                    }
                }
            }
            .buttonStyle(.plain)
            .fixedSize()
            .popover(isPresented: $showSettingsPopover, arrowEdge: .bottom) {
                SettingsPopoverView(coordinator: coordinator) {
                    showSettingsPopover = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                        showSupportPopover = true
                    }
                }
            }

            Button {
                showSupportPopover.toggle()
            } label: {
                Image(systemName: "cup.and.saucer.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(PDTheme.coffeeAccent(scheme))
                    .frame(width: 28, height: 28)
                    .background(
                        Circle().fill(PDTheme.coffeeFill(scheme, active: showSupportPopover))
                    )
                    .overlay(
                        Circle().strokeBorder(
                            PDTheme.coffeeBorder(scheme, active: showSupportPopover),
                            lineWidth: 0.75
                        )
                    )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("Buy Me a Coffee (Scan QR for Ko-fi or Revolut)")
            .popover(isPresented: $showSupportPopover, arrowEdge: .bottom) {
                SupportPopoverView()
            }
        }
        .fixedSize()
    }

    private func iconButton(systemName: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary.opacity(0.85))
                .frame(width: 28, height: 28)
                .background(Circle().fill(PDTheme.pillSurface(scheme)))
                .overlay(Circle().strokeBorder(PDTheme.hairline(scheme), lineWidth: 0.75))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(help)
    }
}
