import SwiftUI
import AppKit

@main
struct TVMirrorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("TVMirror", id: "main") {
            ContentView()
                .environmentObject(model)
                .onAppear { delegate.model = model }
                .background(WindowOpenerBridge(delegate: delegate))
        }
        .defaultSize(width: 460, height: 780)

        MenuBarExtra {
            MenuBarContent().environmentObject(model)
        } label: {
            Image(systemName: model.phase == .running ? "tv.fill" : "tv")
        }
    }
}

struct MenuBarContent: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(model.status)
        Divider()
        Button(model.phase == .running ? "Stop Mirroring" : model.phase == .starting ? "Cancel" : "Start Mirroring") { model.toggle() }
            .disabled(!(model.canStart || model.phase == .running || model.phase == .starting))
        if model.phase == .running {
            Button("Send to TV Again") { model.resendToTV() }
        }
        Button("Show TVMirror") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Divider()
        Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?

    func applicationDidFinishLaunching(_ note: Notification) {
        // Running straight from `swift run` (no .app bundle) still gets a Dock icon and focus.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { false }

    var openMainWindow: (() -> Void)?

    /// Clicking the Dock icon (or opening the app again) brings the window back.
    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showMainWindow() }
        return true
    }

    func showMainWindow() {
        if let w = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" || $0.title == "TVMirror" }) {
            w.makeKeyAndOrderFront(nil)
        } else {
            openMainWindow?()
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Tell the TV to stop before quitting, so it isn't left on a frozen frame.
    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        Task { @MainActor in
            await model.shutdown()
            app.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

/// Hands SwiftUI's openWindow action to the app delegate, which has no environment.
private struct WindowOpenerBridge: View {
    let delegate: AppDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear.onAppear { delegate.openMainWindow = { openWindow(id: "main") } }
    }
}
