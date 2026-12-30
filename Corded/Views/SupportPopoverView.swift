import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

enum SupportMethod: String, CaseIterable, Identifiable {
    case kofi = "Ko-fi"
    case revolut = "Revolut"

    var id: String { rawValue }

    var urlString: String {
        switch self {
        case .kofi: return "https://ko-fi.com/shuushh"
        case .revolut: return "https://revolut.me/shuushh"
        }
    }

    var displayHostPath: String {
        switch self {
        case .kofi: return "ko-fi.com/shuushh"
        case .revolut: return "revolut.me/shuushh"
        }
    }

    var scanHint: String {
        switch self {
        case .kofi: return "Scan on phone to pay via Ko-fi web"
        case .revolut: return "Scan on phone to open in Revolut app"
        }
    }

    var url: URL? {
        URL(string: urlString)
    }

    var accentColor: Color {
        switch self {
        case .kofi: return Color(red: 1.0, green: 0.37, blue: 0.36)
        case .revolut: return PDTheme.iPhoneUSB
        }
    }
}

private enum OfflineQRCodeGenerator {
    private static let context = CIContext()
    private static let cacheLock = NSLock()
    private static var cache: [String: NSImage] = [:]

    /// Generates and caches a razor-sharp QR code completely offline using CoreImage (`CIQRCodeGenerator`).
    static func makeQRCodeImage(for text: String) -> NSImage? {
        if let cached = cacheLock.withLock({ cache[text] }) {
            return cached
        }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"

        guard let outputImage = filter.outputImage else { return nil }

        // Integer nearest-neighbor scale keeps every QR module crisp for fast camera scanning
        let scale: CGFloat = 10.0
        let scaledImage = outputImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cgImage = context.createCGImage(scaledImage, from: scaledImage.extent) else {
            return nil
        }

        let image = NSImage(
            cgImage: cgImage,
            size: NSSize(width: scaledImage.extent.width, height: scaledImage.extent.height)
        )
        cacheLock.withLock {
            cache[text] = image
        }
        return image
    }
}

struct SupportPopoverView: View {
    @State private var selectedMethod: SupportMethod = .kofi
    @State private var copiedLink = false
    @State private var copyResetTask: Task<Void, Never>?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 14) {
            // Header
            HStack(spacing: 9) {
                ZStack {
                    Circle()
                        .fill(selectedMethod.accentColor.opacity(0.16))
                        .frame(width: 30, height: 30)
                    Image(systemName: "cup.and.saucer.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(selectedMethod.accentColor)
                }

                VStack(alignment: .leading, spacing: 1.5) {
                    Text("Buy Me a Coffee")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("Corded is free, offline & source-available.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Spacer()
            }

            // Glass Segmented Switcher (Ko-fi / Revolut)
            HStack(spacing: 3) {
                ForEach(SupportMethod.allCases) { method in
                    let active = selectedMethod == method
                    Button {
                        copyResetTask?.cancel()
                        copyResetTask = nil
                        withAnimation(.snappy(duration: 0.18)) {
                            selectedMethod = method
                            copiedLink = false
                        }
                    } label: {
                        Text(method.rawValue)
                            .font(.system(size: 12, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? Color.primary : Color.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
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
            .padding(3)
            .background(Capsule().fill(PDTheme.pillSurface(scheme)))
            .overlay(Capsule().strokeBorder(PDTheme.hairline(scheme), lineWidth: 0.75))

            // Crisp Offline QR Code Card (White quiet zone for reliable phone camera scanning in Dark & Light mode)
            VStack(spacing: 9) {
                if let qrImage = OfflineQRCodeGenerator.makeQRCodeImage(for: selectedMethod.urlString) {
                    Image(nsImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 164, height: 164)
                        .padding(12)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.75)
                        )
                        .shadow(color: Color(nsColor: .shadowColor).opacity(scheme == .dark ? 0.35 : 0.10), radius: 8, y: 3)
                }

                VStack(spacing: 2) {
                    Text(selectedMethod.scanHint)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.9))
                    Text(selectedMethod.displayHostPath)
                        .font(.system(size: 10.5).monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)

            // Browser / Copy Fallback Buttons
            HStack(spacing: 8) {
                Button {
                    if let url = selectedMethod.url {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text("Open \(selectedMethod.rawValue)")
                            .font(.system(size: 12, weight: .semibold))
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10, weight: .bold))
                    }
                    .foregroundStyle(PDTheme.primaryCTAForeground(scheme))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(PDTheme.primaryCTABackground(scheme)))
                }
                .buttonStyle(.plain)
                .help("Open \(selectedMethod.urlString) in your default browser")

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(selectedMethod.urlString, forType: .string)
                    copyResetTask?.cancel()
                    withAnimation(.snappy(duration: 0.16)) {
                        copiedLink = true
                    }
                    copyResetTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        guard !Task.isCancelled else { return }
                        withAnimation(.snappy(duration: 0.16)) {
                            copiedLink = false
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copiedLink ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(copiedLink ? "Copied" : "Copy")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(copiedLink ? PDTheme.adbTurbo : Color.primary.opacity(0.85))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(PDTheme.pillSurface(scheme)))
                    .overlay(Capsule().strokeBorder(PDTheme.hairline(scheme), lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .help("Copy link to clipboard")
            }

            Divider()

            HStack(spacing: 5) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(PDTheme.adbTurbo)
                Text("Generated 100% offline on your Mac")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(width: 280)
    }
}
