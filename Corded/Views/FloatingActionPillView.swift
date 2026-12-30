import SwiftUI

/// Docked full-width macOS footer bar anchored at the bottom of the window.
/// Keeps destination folder selection, selection summary, live copy progress, and primary
/// "Copy to Mac" actions cleanly grounded without floating over media thumbnails.
struct FloatingActionPillView: View {
    @ObservedObject var coordinator: TransferCoordinator
    @Environment(\.colorScheme) private var scheme

    private var visibleSelectedCount: Int {
        coordinator.filteredMediaItems.reduce(0) { count, item in
            count + (coordinator.selectedItemIDs.contains(item.id) ? 1 : 0)
        }
    }

    var body: some View {
        Group {
            if coordinator.progress.isTransferring {
                copyingFooter
            } else if !coordinator.filteredMediaItems.isEmpty {
                actionFooter
            } else {
                idleFooter
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            VisualEffectView(material: .headerView, blendingMode: .withinWindow)
                .overlay(alignment: .top) {
                    Rectangle()
                        .fill(PDTheme.hairline(scheme))
                        .frame(height: 0.75)
                }
        }
        .animation(.snappy(duration: 0.2), value: coordinator.progress.isTransferring)
        .animation(.snappy(duration: 0.18), value: visibleSelectedCount)
    }

    // MARK: - Unified Action Footer (Copy to Mac enabled ONLY when >= 1 file is selected)

    private var actionFooter: some View {
        let selectedCount = visibleSelectedCount
        let hasSelection = selectedCount > 0

        return HStack(spacing: 12) {
            destinationCluster

            Spacer(minLength: 10)

            HStack(spacing: 8) {
                if hasSelection {
                    Button {
                        coordinator.clearSelection()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .bold))
                            Text("Clear")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(PDTheme.pillSurface(scheme)))
                        .overlay(Capsule().strokeBorder(PDTheme.hairline(scheme), lineWidth: 0.75))
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help("Clear selection")

                    HStack(spacing: 5) {
                        Text("\(selectedCount) \(selectedCount == 1 ? "item" : "items")")
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .lineLimit(1)
                        Text("•")
                            .foregroundStyle(.tertiary)
                        Text(coordinator.selectedTotalSizeText)
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .fixedSize()
                } else {
                    Button {
                        coordinator.selectAllVisible()
                    } label: {
                        Text("Select All")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5.5)
                            .background(Capsule().fill(PDTheme.pillSurface(scheme)))
                            .overlay(Capsule().strokeBorder(PDTheme.hairline(scheme), lineWidth: 0.75))
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help("Select all \(coordinator.filteredMediaItems.count) visible files")
                }

                Button {
                    coordinator.copySelectedToMac()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.to.line.compact")
                            .font(.system(size: 11.5, weight: .bold))
                        Text(hasSelection ? "Copy to Mac (\(selectedCount))" : "Copy to Mac")
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .lineLimit(1)
                    }
                    .foregroundStyle(
                        hasSelection
                            ? PDTheme.primaryCTAForeground(scheme)
                            : Color.secondary.opacity(0.65)
                    )
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6.5)
                    .background(
                        Capsule().fill(
                            hasSelection
                                ? PDTheme.primaryCTABackground(scheme)
                                : PDTheme.pillSurface(scheme)
                        )
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            hasSelection ? Color.clear : PDTheme.hairline(scheme),
                            lineWidth: 0.75
                        )
                    )
                }
                .buttonStyle(.plain)
                .disabled(!hasSelection)
                .fixedSize()
                .help(
                    hasSelection
                        ? "Copy \(selectedCount) selected file(s) to Mac — originals stay untouched on your phone"
                        : "Select at least one file to copy to Mac"
                )
            }
        }
    }

    // MARK: - Live Copy Progress Mode

    private var copyingFooter: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 12) {
                ProgressView()
                    .controlSize(.small)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Copying to Mac… \(coordinator.progress.currentFileName)")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("\(coordinator.progress.completedFiles) of \(coordinator.progress.totalFiles) • Destination: \(coordinator.abbreviatedDestinationPath) • Originals stay untouched on phone")
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 14)

                Text(String(format: "%.1f MB/s", coordinator.progress.speedMBps))
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(PDTheme.adbTurbo)
                    .fixedSize()

                Button {
                    coordinator.cancelTransfer()
                } label: {
                    Text("Cancel")
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4.5)
                        .background(Capsule().fill(PDTheme.pillSurface(scheme)))
                        .overlay(Capsule().strokeBorder(PDTheme.hairline(scheme), lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .fixedSize()
            }

            GeometryReader { geo in
                let rawFraction = coordinator.progress.overallFraction
                let clamped = rawFraction.isFinite ? min(1.0, max(0.0, rawFraction)) : 0.0
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(scheme == .dark ? 0.14 : 0.10))
                    Capsule()
                        .fill(PDTheme.selectionRing)
                        .frame(width: min(geo.size.width, max(8, geo.size.width * clamped)))
                        .animation(.linear(duration: 0.15), value: clamped)
                }
            }
            .frame(height: 3.5)
        }
    }

    // MARK: - Idle Mode (No Phone Connected / Empty View)

    private var idleFooter: some View {
        HStack(spacing: 12) {
            destinationCluster

            Spacer(minLength: 10)

            HStack(spacing: 5) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(PDTheme.adbTurbo)
                Text("100% Offline • Originals Stay Untouched on Phone")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .fixedSize()
        }
    }

    // MARK: - Shared Destination Cluster

    private var destinationCluster: some View {
        HStack(spacing: 6) {
            Text("Save to")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.tertiary)
                .fixedSize()

            Button {
                coordinator.chooseDestinationFolder()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(PDTheme.selectionRing)
                    Text(coordinator.abbreviatedDestinationPath)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.88))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 240, alignment: .leading)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(PDTheme.pillSurface(scheme)))
                .overlay(Capsule().strokeBorder(PDTheme.hairline(scheme), lineWidth: 0.75))
            }
            .buttonStyle(.plain)
            .help("Click to change Mac destination folder")

            Button {
                coordinator.revealDestinationInFinder()
            } label: {
                Image(systemName: "arrow.up.forward.square")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(PDTheme.pillSurface(scheme)))
                    .overlay(Circle().strokeBorder(PDTheme.hairline(scheme), lineWidth: 0.75))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("Reveal destination folder in Finder")
        }
    }
}
