import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct ReconStudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("Recon Studio", id: "main") {
            ContentView().environmentObject(model)
        }
        .defaultSize(width: 1320, height: 820)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Reconstruct") {
                Button("Run Reconstruction") { model.run() }
                    .keyboardShortcut("r", modifiers: [.command])
                    .disabled(!model.canRun)
                Button("Cancel") { model.cancelRun() }
                    .disabled(!model.isRunning)
            }
        }
    }
}
