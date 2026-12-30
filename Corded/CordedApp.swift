import AppKit
import SwiftUI

final class CordedAppDelegate: NSObject, NSApplicationDelegate {
    var onWillTerminate: (() -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let saved = UserDefaults.standard.string(forKey: AppearanceMode.storageKey) ?? AppearanceMode.system.rawValue
        AppearanceMode.applyAppKitAppearance(rawValue: saved)
    }

    func applicationWillTerminate(_ notification: Notification) {
        onWillTerminate?()
    }
}

@main
struct CordedApp: App {
    @NSApplicationDelegateAdaptor(CordedAppDelegate.self) private var appDelegate
    @StateObject private var coordinator: TransferCoordinator
    @StateObject private var systemAppearance = SystemAppearanceObserver()
    @AppStorage(AppearanceMode.storageKey) private var appearanceModeRaw: String = AppearanceMode.system.rawValue

    private var appearanceMode: AppearanceMode {
        AppearanceMode(rawValue: appearanceModeRaw) ?? .system
    }

    private var effectiveColorScheme: ColorScheme {
        appearanceMode.resolvedColorScheme(systemIsDark: systemAppearance.isDark)
    }

    init() {
        let coord = TransferCoordinator()
        _coordinator = StateObject(wrappedValue: coord)
        appDelegate.onWillTerminate = { [weak coord] in
            coord?.shutdown()
        }
    }

    var body: some Scene {
        Window("Corded", id: "main") {
            ContentView(coordinator: coordinator)
                .frame(minWidth: 740, minHeight: 540)
                .preferredColorScheme(effectiveColorScheme)
                .onAppear {
                    AppearanceMode.applyAppKitAppearance(rawValue: appearanceModeRaw)
                }
                .onChange(of: appearanceModeRaw) { _, newValue in
                    AppearanceMode.applyAppKitAppearance(rawValue: newValue)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    NSWorkspace.shared.open(SharedConstants.releasesURL)
                }
            }
            CommandGroup(replacing: .newItem) {}
        }

        MenuBarExtra {
            MenuBarView(coordinator: coordinator)
                .preferredColorScheme(effectiveColorScheme)
        } label: {
            if coordinator.progress.isTransferring {
                Label("Corded", systemImage: "arrow.down.circle.dotted")
            } else {
                Label {
                    Text("Corded")
                } icon: {
                    Image("MenuBarIcon")
                        .renderingMode(.template)
                }
            }
        }
        .menuBarExtraStyle(.window)
    }
}
