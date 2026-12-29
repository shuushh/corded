import AppKit
import SwiftUI

/// Native macOS vibrancy wrapper (`NSVisualEffectView`) for authentic frosted depth.
struct VisualEffectView: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode
    var isEmphasized: Bool = false

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .followsWindowActiveState
        view.isEmphasized = isEmphasized
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.isEmphasized = isEmphasized
    }
}

/// Captures empty-area drags and double-clicks on the custom header bar so double-clicking
/// smoothly fills the screen (or restores the previous window frame) just like a native macOS title bar.
struct WindowHeaderInteractionView: NSViewRepresentable {
    func makeNSView(context: Context) -> HeaderInteractionNSView {
        HeaderInteractionNSView()
    }

    func updateNSView(_ nsView: HeaderInteractionNSView, context: Context) {}

    final class HeaderInteractionNSView: NSView {
        private var savedRestoreFrame: NSRect?
        private var titleBarDoubleClickMonitor: Any?

        override var mouseDownCanMoveWindow: Bool { true }

        deinit {
            removeMonitor()
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil {
                removeMonitor()
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            installMonitorIfNeeded()
        }

        private func installMonitorIfNeeded() {
            guard titleBarDoubleClickMonitor == nil else { return }
            titleBarDoubleClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard let self,
                      let window = self.window,
                      event.window === window,
                      event.clickCount == 2 else {
                    return event
                }
                let loc = event.locationInWindow
                // Top system traffic-light strip (right of the red/yellow/green buttons)
                if loc.y >= window.contentLayoutRect.maxY && loc.x > 78 {
                    self.handleTitleBarDoubleClick(on: window)
                    return nil
                }
                return event
            }
        }

        private func removeMonitor() {
            if let monitor = titleBarDoubleClickMonitor {
                NSEvent.removeMonitor(monitor)
                titleBarDoubleClickMonitor = nil
            }
        }

        override func mouseDown(with event: NSEvent) {
            guard let window else {
                super.mouseDown(with: event)
                return
            }

            if event.clickCount == 2 {
                handleTitleBarDoubleClick(on: window)
            } else if event.clickCount == 1 {
                window.performDrag(with: event)
            }
        }

        private func handleTitleBarDoubleClick(on window: NSWindow) {
            let globalPrefs = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
            let action = (globalPrefs?["AppleActionOnDoubleClick"] as? String) ?? "Maximize"

            if action == "None" {
                return
            }
            if action == "Minimize" {
                window.miniaturize(nil)
                return
            }

            guard let screen = window.screen ?? NSScreen.main else {
                window.performZoom(nil)
                return
            }

            let targetFrame = screen.visibleFrame
            let current = window.frame
            let isAlreadyFilled =
                abs(current.origin.x - targetFrame.origin.x) <= 6 &&
                abs(current.origin.y - targetFrame.origin.y) <= 6 &&
                abs(current.size.width - targetFrame.size.width) <= 6 &&
                abs(current.size.height - targetFrame.size.height) <= 6

            if isAlreadyFilled, let restore = savedRestoreFrame {
                savedRestoreFrame = nil
                window.setFrame(restore, display: true, animate: true)
            } else if !isAlreadyFilled {
                savedRestoreFrame = current
                window.setFrame(targetFrame, display: true, animate: true)
            } else {
                window.performZoom(nil)
            }
        }
    }
}

/// Cohesive, refined palette inspired by Raycast, Arc, and pro cinema ingest utilities.
enum PDTheme {
    // Semantic transport & status tones (avoiding raw default macOS blue everywhere)
    static let adbTurbo = Color(red: 0.20, green: 0.83, blue: 0.60)      // Emerald mint glow
    static let iPhoneUSB = Color(red: 0.38, green: 0.68, blue: 0.96)     // Cool anodized ice-blue
    static let mtpNeutral = Color(red: 0.62, green: 0.66, blue: 0.72)    // Brushed titanium neutral
    static let warningAmber = Color(red: 0.96, green: 0.65, blue: 0.18)  // Warm studio amber

    // Soft muted pastel yellow for the Support / Buy Me a Coffee accent
    static func coffeeAccent(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.91, green: 0.80, blue: 0.48)
            : Color(red: 0.72, green: 0.56, blue: 0.18)
    }

    static func coffeeFill(_ scheme: ColorScheme, active: Bool) -> Color {
        if scheme == .dark {
            return Color(red: 0.91, green: 0.80, blue: 0.48).opacity(active ? 0.20 : 0.11)
        } else {
            return Color(red: 0.93, green: 0.82, blue: 0.46).opacity(active ? 0.30 : 0.18)
        }
    }

    static func coffeeBorder(_ scheme: ColorScheme, active: Bool) -> Color {
        if scheme == .dark {
            return Color(red: 0.91, green: 0.80, blue: 0.48).opacity(active ? 0.45 : 0.25)
        } else {
            return Color(red: 0.76, green: 0.60, blue: 0.20).opacity(active ? 0.45 : 0.26)
        }
    }

    // Selection & accent highlights (crisp seafoam-teal ring — distinct from raw system blue)
    static let selectionRing = Color(red: 0.22, green: 0.82, blue: 0.76)

    // Elevated glass hairlines & surfaces
    static func cardSurface(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.045) : Color.black.opacity(0.035)
    }

    static func pillSurface(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.075) : Color.black.opacity(0.055)
    }

    static func hairline(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.09)
    }

    static func strongHairline(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.18) : Color.black.opacity(0.14)
    }

    static func primaryCTABackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(white: 0.95) : Color(red: 0.11, green: 0.12, blue: 0.15)
    }

    static func primaryCTAForeground(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.08, green: 0.09, blue: 0.11) : Color.white
    }

    // Cinema ingest dark video card gradient (replaces generic bright purple placeholders)
    static let videoCardGradient = LinearGradient(
        colors: [
            Color(red: 0.13, green: 0.15, blue: 0.19),
            Color(red: 0.08, green: 0.09, blue: 0.12),
            Color(red: 0.05, green: 0.06, blue: 0.08)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let photoCardGradient = LinearGradient(
        colors: [
            Color(red: 0.14, green: 0.15, blue: 0.18),
            Color(red: 0.09, green: 0.10, blue: 0.13)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

struct StatusGlowPill: View {
    let label: String
    let tint: Color
    var glowing: Bool = false

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(tint)
                .frame(width: 6, height: 6)
                .shadow(color: glowing ? tint.opacity(0.85) : .clear, radius: glowing ? 4 : 0)
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(glowing ? tint : Color.primary.opacity(0.82))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .fixedSize()
        .background(
            Capsule()
                .fill(tint.opacity(scheme == .dark ? 0.14 : 0.12))
        )
        .overlay(
            Capsule()
                .strokeBorder(tint.opacity(glowing ? 0.38 : 0.22), lineWidth: 0.75)
        )
    }
}
