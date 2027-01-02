import SwiftUI

@main
struct RecastApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Recast", id: "main") {
            ContentView()
                .environment(delegate.queue)
        }
        .defaultSize(width: 680, height: 540)
        .commands { AppCommands(queue: delegate.queue) }

        Settings {
            SettingsView()
                .environment(delegate.queue)
        }
    }
}

/// Joins the files selected in the window. Missing when they can't be joined.
private struct JoinFilesKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var joinFiles: (() -> Void)? {
        get { self[JoinFilesKey.self] }
        set { self[JoinFilesKey.self] = newValue }
    }
}

struct AppCommands: Commands {
    let queue: ConversionQueue
    @FocusedValue(\.joinFiles) private var joinFiles

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Add Files…") { queue.chooseFiles() }
                .keyboardShortcut("o")
        }
        CommandMenu("Conversion") {
            Button("Convert") { queue.convertAll() }
                .keyboardShortcut("r")
                .disabled(queue.convertible.isEmpty || queue.tools == nil)
            Button("Stop") { queue.cancelAll() }
                .keyboardShortcut(".")
                .disabled(!queue.isBusy)
            Divider()
            Button("Join Selected Files") { joinFiles?() }
                .keyboardShortcut("j")
                .disabled(joinFiles == nil)
            Divider()
            Button("Remove Finished") { queue.removeFinished() }
                .disabled(!queue.hasFinished)
            Button("Remove All") { queue.removeAll() }
                .disabled(queue.items.isEmpty)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let queue = ConversionQueue()
    private var activity: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        queue.onBusyChange = { [weak self] busy in self?.keepAwake(busy) }
        queue.onFinish = { failures in
            guard !NSApp.isActive else { return }
            NSSound(named: failures == 0 ? "Glass" : "Basso")?.play()
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    /// Files dropped on the Dock icon, or opened with Open With in Finder.
    func application(_ application: NSApplication, open urls: [URL]) {
        queue.add(urls.filter(\.isFileURL))
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard queue.isBusy else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Stop converting and quit?"
        alert.informativeText = "Files that aren’t finished will be discarded."
        alert.addButton(withTitle: "Stop and Quit")
        alert.addButton(withTitle: "Keep Converting")
        guard alert.runModal() == .alertFirstButtonReturn else {
            // Quitting may have come from closing the window, so bring it back.
            NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
            return .terminateCancel
        }
        // Give ffmpeg a moment to exit and its partial files a chance to be deleted.
        queue.cancelAll()
        Task {
            for _ in 0..<40 where queue.isBusy { try? await Task.sleep(for: .milliseconds(50)) }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func keepAwake(_ busy: Bool) {
        if busy, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Converting files")
        } else if !busy, let current = activity {
            ProcessInfo.processInfo.endActivity(current)
            activity = nil
        }
    }
}
