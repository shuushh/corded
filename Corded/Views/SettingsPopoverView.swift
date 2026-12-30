import AppKit
import SwiftUI

struct SettingsPopoverView: View {
    private enum SettingsTab: String, CaseIterable, Identifiable {
        case general = "General"
        case devicesAndFinder = "Devices & Finder"

        var id: String { rawValue }
    }

    @ObservedObject var coordinator: TransferCoordinator
    var onOpenSupport: (() -> Void)? = nil

    @AppStorage(AppearanceMode.storageKey) private var appearanceModeRaw: String = AppearanceMode.system.rawValue
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab: SettingsTab = .general

    private var appearanceBinding: Binding<AppearanceMode> {
        Binding(
            get: { AppearanceMode(rawValue: appearanceModeRaw) ?? .system },
            set: { newMode in
                appearanceModeRaw = newMode.rawValue
            }
        )
    }

    private var finderCacheSizeText: String {
        if coordinator.finderCacheSummary == "Checking…" {
            return "Checking…"
        }
        if coordinator.finderCachedBytes <= 0 {
            return "0 KB"
        }
        return ByteCountFormatter.string(fromByteCount: coordinator.finderCachedBytes, countStyle: .file)
    }

    private var androidStatusInfo: (label: String, tint: Color, tooltip: String) {
        if coordinator.adbState.isAuthorized {
            return (
                "ADB Turbo Ready",
                PDTheme.adbTurbo,
                "Peak USB-C transfer speed active via local sandboxed ADB."
            )
        } else if coordinator.adbState.isUnauthorized {
            return (
                "Tap Allow on Phone",
                PDTheme.warningAmber,
                "Unlock your Android phone and approve the USB Debugging prompt to enable ADB Turbo."
            )
        } else if coordinator.adbState.isUnavailable {
            return (
                "ADB Unavailable",
                PDTheme.warningAmber,
                coordinator.adbState.unavailableReason ?? "Bundled ADB client is unavailable; using MTP fallback."
            )
        } else {
            return (
                "MTP Plug-and-Play",
                Color.secondary.opacity(0.6),
                "Using standard MTP. Enable USB Debugging on your Android device for faster ADB Turbo transfers."
            )
        }
    }

    private var canShowADBSetupGuide: Bool {
        coordinator.useFasterADBMode &&
        !coordinator.adbState.isAuthorized &&
        coordinator.selectedDevice?.kind != .iPhone
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Settings", selection: $selectedTab) {
                ForEach(SettingsTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Group {
                switch selectedTab {
                case .general:
                    generalTab
                case .devicesAndFinder:
                    devicesAndFinderTab
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()

            footerRow
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(width: 376)
        .onAppear {
            coordinator.finderCacheActionMessage = nil
            Task { await coordinator.refreshFinderCacheMetrics() }
        }
    }

    // MARK: - General Tab

    private var generalTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Appearance
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text("Appearance")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Text((AppearanceMode(rawValue: appearanceModeRaw) ?? .system).label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                AppearanceToggleButton(mode: appearanceBinding)
            }

            Divider()

            // Destination Folder
            VStack(alignment: .leading, spacing: 7) {
                Text("Destination Folder")
                    .font(.subheadline.weight(.medium))

                HStack(spacing: 6) {
                    Image(systemName: "folder")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)

                    Text(coordinator.abbreviatedDestinationPath)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(coordinator.destinationURL.path)

                    Button("Change") {
                        coordinator.chooseDestinationFolder()
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .help("Choose where copied files are saved on your Mac")

                    Button("Reveal") {
                        coordinator.revealDestinationInFinder()
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .help("Reveal destination folder in Finder")
                }

                Text("Originals always remain untouched on your phone.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Divider()

            // Duplicate Policy
            VStack(alignment: .leading, spacing: 7) {
                Text("Duplicate Policy")
                    .font(.subheadline.weight(.medium))

                Picker("Duplicate Policy", selection: $coordinator.duplicatePolicy) {
                    ForEach(DuplicateResolutionPolicy.allCases) { policy in
                        Text(policy.rawValue).tag(policy)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)

                Text("Existing files at the destination are never overwritten.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Divider()

            // Updates (100% Offline)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Updates")
                            .font(.subheadline.weight(.medium))
                        Text("Version \(SharedConstants.appVersionString)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button("Check for Updates…") {
                        NSWorkspace.shared.open(SharedConstants.releasesURL)
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .help("Open GitHub Releases in your default browser to compare versions")
                }

                Text("Corded never connects to the internet automatically—clicking opens GitHub Releases in your browser so you can compare versions.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Devices & Finder Tab

    private var devicesAndFinderTab: some View {
        let status = androidStatusInfo
        let autoEvictSeconds = Int(SharedConstants.FinderCachePolicy.autoEvictDelaySeconds)
        let standaloneItems = SharedConstants.FinderCachePolicy.maxStandaloneIPhoneItems.formatted()
        let standaloneIdle = Int(SharedConstants.FinderCachePolicy.standaloneIPhoneIdleSeconds)

        return VStack(alignment: .leading, spacing: 14) {
            // Android Turbo Mode
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .center, spacing: 10) {
                    Text("Android Turbo Mode")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Toggle("Android Turbo Mode", isOn: $coordinator.useFasterADBMode)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                HStack(spacing: 6) {
                    Circle()
                        .fill(status.tint)
                        .frame(width: 6, height: 6)

                    Text(status.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    if canShowADBSetupGuide {
                        Button(coordinator.showADBSetupCard ? "Hide Guide" : "Setup Guide") {
                            withAnimation(.snappy(duration: 0.2)) {
                                coordinator.toggleADBSetupCard()
                            }
                            dismiss()
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                        .fixedSize()
                    }
                }
                .help(status.tooltip)
            }

            Divider()

            // Standalone iPhone in Finder
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .center, spacing: 10) {
                    Text("Standalone iPhone in Finder")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Toggle("Standalone iPhone in Finder", isOn: $coordinator.standaloneIPhoneFinderEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                Text("Browse iPhone in Finder even when Corded is closed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .help(
                "Shows up to the newest \(standaloneItems) iPhone items in Finder after quitting Corded, and automatically frees memory after \(standaloneIdle)s idle or under memory pressure."
            )

            Divider()

            // Finder Cache
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .center, spacing: 8) {
                    Text("Finder Cache")
                        .font(.subheadline.weight(.medium))

                    Spacer()

                    Text(finderCacheSizeText)
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(coordinator.finderCacheSummary)

                    Button {
                        coordinator.clearFinderCache()
                    } label: {
                        if coordinator.isClearingFinderCache {
                            ProgressView()
                                .controlSize(.mini)
                                .frame(width: 32)
                        } else {
                            Text("Clear")
                        }
                    }
                    .controlSize(.small)
                    .disabled(coordinator.isClearingFinderCache)
                    .fixedSize()
                    .help("Evict cached Finder previews and temporary staging files")
                }

                Text(
                    coordinator.finderCacheActionMessage
                        ?? "Auto-evicts after \(autoEvictSeconds)s · \(coordinator.finderDomainStatus)"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            }
            .help(
                "Automatically frees viewed Finder files after \(autoEvictSeconds)s and blocks bulk folder downloads or files over \(SharedConstants.FinderCachePolicy.maxSingleFileDisplay) from filling Mac storage."
            )
        }
    }

    // MARK: - Compact Footer

    private var footerRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Text("Corded \(SharedConstants.formattedVersion) · Offline")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .help("Offline Sandbox • Atomic .part transfers • Originals untouched on phone • Apple Silicon (arm64)")

            Spacer()

            if let onOpenSupport {
                Button {
                    onOpenSupport()
                } label: {
                    Label("Support", systemImage: "cup.and.saucer")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Buy Me a Coffee (QR for Ko-fi or Revolut)")
            }
        }
    }
}
