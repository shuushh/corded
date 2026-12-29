import SwiftUI

/// Sleek floating glass capsule at bottom center of the window.
/// Smoothly adapts between:
/// - Active Selection Pill (`12 items • 1.4 GB` + destination chip + primary `Copy to Mac` button)
/// - Live Copy Progress Pill (`Copying to Mac…` + progress bar + `.monospacedDigit()` MB/s + `Cancel`)
/// - Compact Ready Pill when media is loaded with no selection (`Copy All to Mac` quick action)
struct FloatingActionPillView: View {
    @ObservedObject var coordinator: TransferCoordinator
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Group {
            if coordinator.progress.isTransferring {
                copyingPill
            } else if !coordinator.selectedItemIDs.isEmpty {
                selectionPill
            } else if !coordinator.filteredMediaItems.isEmpty {
                quickCopyAllPill
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.84), value: coordinator.progress.isTransferring)
        .animation(.spring(response: 0.30, dampingFraction: 0.84), value: coordinator.selectedItemIDs.count)
    }

    // MARK: - Selection Mode

    private var selectionPill: some View {
        HStack(spacing: 12) {
            Button {
                coordinator.clearSelection()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(PDTheme.pillSurface(scheme)))
            }
            .buttonStyle(.plain)
            .help("Clear selection")

            HStack(spacing: 6) {
                Text("\(coordinator.selectedItemIDs.count) \(coordinator.selectedItemIDs.count == 1 ? "item" : "items")")
                    .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                    .lineLimit(1)
                Text("•")
                    .foregroundStyle(.tertiary)
                Text(coordinator.selectedTotalSizeText)
                    .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .fixedSize()

            Divider()
                .frame(height: 18)
                .opacity(0.45)

            destinationChip

            Button {
                coordinator.copySelectedToMac()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.to.line.compact")
                        .font(.system(size: 11.5, weight: .bold))
                    Text("Copy to Mac")
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .foregroundStyle(PDTheme.primaryCTAForeground(scheme))
                .padding(.horizontal, 16)
                .padding(.vertical, 7.5)
                .background(Capsule().fill(PDTheme.primaryCTABackground(scheme)))
            }
            .buttonStyle(.plain)
            .help("Copy selected files to Mac — originals stay untouched on your phone")
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .padding(.vertical, 7)
        .background(glassPillBackground)
    }

    // MARK: - Live Copy Progress Mode

    private var copyingPill: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                ProgressView()
                    .controlSize(.small)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Copying to Mac… \(coordinator.progress.currentFileName)")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("\(coordinator.progress.completedFiles) of \(coordinator.progress.totalFiles) • Originals stay untouched on phone")
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 16)

                Text(String(format: "%.1f MB/s", coordinator.progress.speedMBps))
                    .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(PDTheme.adbTurbo)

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
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(scheme == .dark ? 0.14 : 0.10))
                    Capsule()
                        .fill(PDTheme.selectionRing)
                        .frame(width: max(8, geo.size.width * coordinator.progress.overallFraction))
                        .animation(.linear(duration: 0.15), value: coordinator.progress.overallFraction)
                }
            }
            .frame(height: 4)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(minWidth: 360, idealWidth: 480, maxWidth: 500)
        .background(glassRoundedBackground)
    }

    // MARK: - Subtle Ready Pill (No Selection)

    private var quickCopyAllPill: some View {
        HStack(spacing: 10) {
            destinationChip

            Divider()
                .frame(height: 16)
                .opacity(0.4)

            Button {
                coordinator.selectAllVisible()
            } label: {
                Text("Select All")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
            }
            .buttonStyle(.plain)

            Button {
                coordinator.copyAllToMac()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 12))
                    Text("Copy All to Mac (\(coordinator.filteredMediaItems.count))")
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                }
                .foregroundStyle(PDTheme.primaryCTAForeground(scheme))
                .padding(.horizontal, 13)
                .padding(.vertical, 6.5)
                .background(Capsule().fill(PDTheme.primaryCTABackground(scheme)))
            }
            .buttonStyle(.plain)
            .help("Copy all visible files to Mac — originals stay untouched on your phone")
        }
        .padding(.leading, 10)
        .padding(.trailing, 7)
        .padding(.vertical, 6)
        .background(glassPillBackground)
    }

    // MARK: - Shared Pieces

    private var destinationChip: some View {
        Button {
            coordinator.chooseDestinationFolder()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text(coordinator.abbreviatedDestinationPath)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 175)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(PDTheme.pillSurface(scheme)))
        }
        .buttonStyle(.plain)
        .help("Click to change Mac destination folder")
    }

    private var glassPillBackground: some View {
        Capsule()
            .fill(.regularMaterial)
            .overlay(
                Capsule()
                    .strokeBorder(PDTheme.strongHairline(scheme), lineWidth: 0.75)
            )
            .shadow(color: .black.opacity(scheme == .dark ? 0.42 : 0.16), radius: 22, y: 10)
    }

    private var glassRoundedBackground: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(.regularMaterial)
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(PDTheme.strongHairline(scheme), lineWidth: 0.75)
            )
            .shadow(color: .black.opacity(scheme == .dark ? 0.45 : 0.18), radius: 24, y: 10)
    }
}
