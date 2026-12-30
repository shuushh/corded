import SwiftUI

struct MenuBarView: View {
    @ObservedObject var coordinator: TransferCoordinator
    @Environment(\.openWindow) private var openWindow

    private var visibleSelectedCount: Int {
        coordinator.filteredMediaItems.reduce(0) { count, item in
            count + (coordinator.selectedItemIDs.contains(item.id) ? 1 : 0)
        }
    }

    private func deviceSubtitle(for device: ConnectedDevice) -> String {
        if device.transport == .mtpFallback,
           let unauthSerial = coordinator.adbState.unauthorizedSerial,
           (device.serial == unauthSerial || coordinator.devices.filter({ $0.kind == .android }).count == 1) {
            return "Tap Allow USB Debugging"
        }
        return device.subtitle
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(PDTheme.selectionRing)
                Text("Corded")
                    .font(.system(size: 13.5, weight: .semibold))
                Text("v\(SharedConstants.appVersionString)")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                StatusGlowPill(label: "Offline", tint: PDTheme.adbTurbo, glowing: true)
            }

            Divider()

            if coordinator.devices.isEmpty {
                Label("No USB phone connected", systemImage: "cable.connector.horizontal")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(coordinator.devices) { device in
                    HStack(spacing: 8) {
                        Image(systemName: device.systemIconName)
                            .foregroundStyle(device.kind == .iPhone ? PDTheme.iPhoneUSB : PDTheme.adbTurbo)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(device.name)
                                .font(.system(size: 12, weight: .semibold))
                            Text(deviceSubtitle(for: device))
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }
            }

            if coordinator.progress.isTransferring {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(coordinator.progress.currentFileName)
                            .font(.system(size: 11.5))
                            .lineLimit(1)
                        Spacer()
                        Text(String(format: "%.1f MB/s", coordinator.progress.speedMBps))
                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(PDTheme.adbTurbo)
                    }
                    ProgressView(value: coordinator.progress.overallFraction)
                        .progressViewStyle(.linear)
                }
            }

            Divider()

            Button("Open Corded") {
                openWindow(id: "main")
                NSApp.activate()
            }

            Button(visibleSelectedCount == 0
                   ? "Copy Selected to Mac"
                   : "Copy Selected to Mac (\(visibleSelectedCount))") {
                coordinator.copySelectedToMac()
            }
            .disabled(visibleSelectedCount == 0 || coordinator.progress.isTransferring)

            Button("Reveal \(coordinator.abbreviatedDestinationPath)") {
                coordinator.revealDestinationInFinder()
            }

            Divider()

            Button("Quit Corded") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        }
        .padding(13)
        .frame(width: 275)
    }
}
