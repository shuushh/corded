import AppKit
import SwiftUI

final class CordedAppDelegate: NSObject, NSApplicationDelegate {
    var onWillTerminate: (() -> Void)?

    func applicationWillTerminate(_ notification: Notification) {
        onWillTerminate?()
    }
}

@main
struct CordedApp: App {
    @NSApplicationDelegateAdaptor(CordedAppDelegate.self) private var appDelegate
    @StateObject private var coordinator = TransferCoordinator()

    var body: some Scene {
        WindowGroup("Corded", id: "main") {
            ContentView(coordinator: coordinator)
                .frame(minWidth: 740, minHeight: 540)
                .onAppear {
                    let coord = coordinator
                    appDelegate.onWillTerminate = { [weak coord] in
                        coord?.shutdown()
                    }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        MenuBarExtra {
            MenuBarView(coordinator: coordinator)
        } label: {
            Label("Corded", systemImage: coordinator.progress.isTransferring
                  ? "arrow.down.circle.dotted"
                  : "iphone.and.arrow.forward")
        }
        .menuBarExtraStyle(.window)
    }
}
