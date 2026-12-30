import SwiftUI

struct SettingsPopoverView: View {
    @ObservedObject var coordinator: TransferCoordinator
    var onOpenSupport: (() -> Void)? = nil
    @AppStorage(AppearanceMode.storageKey) private var appearanceModeRaw: String = AppearanceMode.system.rawValue
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    private var appearanceBinding: Binding<AppearanceMode> {
        Binding(
            get: { AppearanceMode(rawValue: appearanceModeRaw) ?? .system },
            set: { newMode in
                appearanceModeRaw = newMode.rawValue
            }
        )
    }

    var body: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 14) {
            // Appearance Section
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    sectionLabel("Appearance", icon: "circle.lefthalf.filled")
                    Spacer()
                    Text(appearanceBinding.wrappedValue.label)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }

                AppearanceToggleButton(mode: appearanceBinding)
            }

            // Destination Folder Section
            VStack(alignment: .leading, spacing: 8) {
                sectionLabel("Destination Folder", icon: "folder.fill")

                VStack(alignment: .leading, spacing: 8) {
                    Text(coordinator.abbreviatedDestinationPath)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(2)
                        .truncationMode(.middle)

                    HStack(spacing: 8) {
                        Button("Change Folder…") {
                            coordinator.chooseDestinationFolder()
                        }
                        .controlSize(.small)

                        Button("Reveal in Finder") {
                            coordinator.revealDestinationInFinder()
                        }
                        .controlSize(.small)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(PDTheme.cardSurface(scheme)))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(PDTheme.hairline(scheme), lineWidth: 0.75))
            }

            // Android ADB Turbo Section
            VStack(alignment: .leading, spacing: 8) {
                sectionLabel("Android Transfer Mode", icon: "bolt.fill")

                VStack(alignment: .leading, spacing: 8) {
                    Toggle(isOn: $coordinator.useFasterADBMode) {
                        Text("Use faster ADB mode (Turbo)")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .toggleStyle(.checkbox)

                    HStack(spacing: 8) {
                        if coordinator.adbState.isAuthorized {
                            StatusGlowPill(label: "ADB Turbo Ready", tint: PDTheme.adbTurbo, glowing: true)
                        } else if coordinator.adbState.isUnauthorized {
                            StatusGlowPill(label: "Tap Allow on Phone", tint: PDTheme.warningAmber, glowing: true)
                        } else if coordinator.adbState.isUnavailable {
                            StatusGlowPill(label: "ADB Unavailable", tint: PDTheme.warningAmber, glowing: false)
                        } else {
                            StatusGlowPill(label: "MTP Plug-and-Play Active", tint: PDTheme.mtpNeutral, glowing: false)
                        }

                        Spacer()

                        if coordinator.useFasterADBMode,
                           !coordinator.adbState.isAuthorized,
                           (coordinator.hasAndroidDevice || coordinator.adbState.isUnauthorized || coordinator.adbState.isUnavailable) {
                            Button(coordinator.showADBSetupCard ? "Hide Guide" : "Setup Guide") {
                                withAnimation(.snappy(duration: 0.2)) {
                                    coordinator.toggleADBSetupCard()
                                }
                                dismiss()
                            }
                            .font(.system(size: 11, weight: .medium))
                            .buttonStyle(.plain)
                            .foregroundStyle(PDTheme.selectionRing)
                        }
                    }

                    if let reason = coordinator.adbState.unavailableReason {
                        Text(reason)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(PDTheme.cardSurface(scheme)))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(PDTheme.hairline(scheme), lineWidth: 0.75))
            }

            // Duplicate Handling
            VStack(alignment: .leading, spacing: 6) {
                sectionLabel("Duplicate Policy", icon: "doc.on.doc")
                Picker("", selection: $coordinator.duplicatePolicy) {
                    ForEach(DuplicateResolutionPolicy.allCases) { policy in
                        Text(policy.rawValue).tag(policy)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            // Finder Cache & Storage Protection
            VStack(alignment: .leading, spacing: 8) {
                sectionLabel("Finder Cache & Storage", icon: "internaldrive")

                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 6) {
                        Text(coordinator.finderCacheSummary)
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .lineLimit(1)
                        Spacer()
                        Text("Auto-evict \(Int(SharedConstants.FinderCachePolicy.autoEvictDelaySeconds))s")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(PDTheme.adbTurbo)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2.5)
                            .background(Capsule().fill(PDTheme.adbTurbo.opacity(0.14)))
                    }

                    Text("Automatically frees viewed files and blocks bulk folder downloads or files over \(SharedConstants.FinderCachePolicy.maxSingleFileDisplay) from filling Mac storage.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Divider()

                    Toggle(isOn: $coordinator.standaloneIPhoneFinderEnabled) {
                        Text("Browse iPhone in Finder when Corded is closed")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .toggleStyle(.checkbox)

                    Text("Optional standalone mode: shows up to the newest \(SharedConstants.FinderCachePolicy.maxStandaloneIPhoneItems.formatted()) iPhone items in Finder after quitting Corded, and automatically frees RAM after \(Int(SharedConstants.FinderCachePolicy.standaloneIPhoneIdleSeconds))s idle or under memory pressure.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        Button {
                            coordinator.clearFinderCache()
                        } label: {
                            HStack(spacing: 5) {
                                if coordinator.isClearingFinderCache {
                                    ProgressView()
                                        .controlSize(.mini)
                                } else {
                                    Image(systemName: "trash")
                                        .font(.system(size: 10.5, weight: .semibold))
                                }
                                Text(coordinator.isClearingFinderCache ? "Clearing…" : "Clear Finder Cache")
                                    .font(.system(size: 11.5, weight: .semibold))
                            }
                        }
                        .controlSize(.small)
                        .disabled(coordinator.isClearingFinderCache)

                        Spacer()
                    }

                    if let msg = coordinator.finderCacheActionMessage {
                        Text(msg)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(PDTheme.selectionRing)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(PDTheme.cardSurface(scheme)))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(PDTheme.hairline(scheme), lineWidth: 0.75))
            }

            Divider()

            // Finder Sidebar + Offline Security Footer
            HStack(spacing: 8) {
                Image(systemName: "macwindow.on.rectangle")
                    .font(.system(size: 12))
                    .foregroundStyle(PDTheme.selectionRing)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Finder Sidebar • Corded")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(coordinator.finderDomainStatus)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            HStack(spacing: 6) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(PDTheme.adbTurbo)
                Text("Offline Sandbox • Atomic .part • Originals Untouched on Phone")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            if let onOpenSupport {
                Button {
                    onOpenSupport()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "cup.and.saucer.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(PDTheme.coffeeAccent(scheme))
                        Text("Buy Me a Coffee")
                            .font(.system(size: 11.5, weight: .semibold))
                        Spacer()
                        Text("QR • Ko-fi / Revolut")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        Image(systemName: "qrcode")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7.5)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(PDTheme.cardSurface(scheme)))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(PDTheme.hairline(scheme), lineWidth: 0.75))
                }
                .buttonStyle(.plain)
            }

            HStack {
                Text("Corded \(SharedConstants.formattedVersion)")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.tertiary)
                Spacer()
                Text("Apple Silicon (arm64)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
            }
            .padding(.top, 2)
        }
        .padding(16)
        }
        .frame(width: 315)
        .frame(maxHeight: 560)
        .onAppear {
            coordinator.finderCacheActionMessage = nil
            Task { await coordinator.refreshFinderCacheMetrics() }
        }
    }

    private func sectionLabel(_ title: String, icon: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(title.uppercased())
                .font(.system(size: 10, weight: .bold))
                .tracking(0.6)
                .foregroundStyle(.secondary)
        }
    }
}
