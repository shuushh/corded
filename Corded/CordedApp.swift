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
    @AppStorage(AppearanceMode.storageKey) private var appearanceModeRaw: String = AppearanceMode.system.rawValue

    private var appearanceMode: AppearanceMode {
        AppearanceMode(rawValue: appearanceModeRaw) ?? .system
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
                .preferredColorScheme(appearanceMode.preferredColorScheme)
                .onAppear {
                    AppearanceMode.applyAppKitAppearance(rawValue: appearanceModeRaw)
                }
                .onChange(of: appearanceModeRaw) { _, newValue in
                    AppearanceMode.applyAppKitAppearance(rawValue: newValue)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        MenuBarExtra {
            MenuBarView(coordinator: coordinator)
                .preferredColorScheme(appearanceMode.preferredColorScheme)
        } label: {
            Label("Corded", systemImage: coordinator.progress.isTransferring
                  ? "arrow.down.circle.dotted"
                  : "iphone.and.arrow.forward")
        }
        .menuBarExtraStyle(.window)
    }
}
