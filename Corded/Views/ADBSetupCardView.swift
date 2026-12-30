import SwiftUI

struct ADBSetupCardView: View {
    let adbState: ADBConnectionState
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let accent: Color = adbState.isUnavailable
            ? PDTheme.warningAmber
            : (adbState.isUnauthorized ? PDTheme.warningAmber : PDTheme.adbTurbo)

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(accent.opacity(0.16))
                        .frame(width: 28, height: 28)
                    Image(systemName: adbState.isUnavailable
                          ? "exclamationmark.triangle.fill"
                          : (adbState.isUnauthorized ? "checkmark.shield.fill" : "bolt.fill"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(accent)
                }

                VStack(alignment: .leading, spacing: 2) {
                    if let reason = adbState.unavailableReason {
                        Text("ADB Turbo Unavailable")
                            .font(.system(size: 13, weight: .semibold))
                        Text("\(reason) — using plug-and-play MTP fallback instead.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    } else {
                        Text(adbState.isUnauthorized
                             ? "Tap \"Allow\" on Your Android Phone"
                             : "Enable ADB Turbo Mode for Fastest 4K/8K Transfers")
                            .font(.system(size: 13, weight: .semibold))
                        Text(adbState.isUnauthorized
                             ? "USB Debugging detected. Approve the prompt on your phone to switch seamlessly."
                             : "Using plug-and-play MTP right now. Complete these 3 steps for direct ADB speed:")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                if !adbState.isUnavailable {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("Listening every 1.5s")
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(PDTheme.pillSurface(scheme)))
                }

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(PDTheme.pillSurface(scheme)))
                }
                .buttonStyle(.plain)
                .help("Dismiss setup guide")
            }

            if !adbState.isUnavailable {
                HStack(alignment: .top, spacing: 10) {
                    stepBadge(
                        number: "1",
                        title: "Enable Developer Options",
                        detail: "Settings → About phone → tap Build number 7 times.",
                        highlighted: !adbState.isUnauthorized
                    )
                    stepBadge(
                        number: "2",
                        title: "Turn On USB Debugging",
                        detail: "Settings → System → Developer options → USB debugging.",
                        highlighted: !adbState.isUnauthorized
                    )
                    stepBadge(
                        number: "3",
                        title: "Tap \"Allow\" on Phone",
                        detail: "Approve the prompt—Corded switches automatically with no replug.",
                        highlighted: adbState.isUnauthorized
                    )
                }
            }
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(accent.opacity(0.32), lineWidth: 1)
        )
    }

    private func stepBadge(number: String, title: String, detail: String, highlighted: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(number)
                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                    .foregroundStyle(highlighted ? PDTheme.onSelectionRingInk : Color.primary)
                    .frame(width: 17, height: 17)
                    .background(Circle().fill(highlighted ? PDTheme.selectionRing : Color.primary.opacity(0.14)))
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
            }
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(PDTheme.cardSurface(scheme))
        )
    }
}
