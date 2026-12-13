import AppKit
import SwiftUI

@main
struct LocalMonitorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusController: StatusBarController?
    private let model = LocalMonitorPreview.makeModel()

    func applicationWillFinishLaunching(_ notification: Notification) {
        DockIconController.shared.settingsChanged()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.confirmExternalStop = { port in
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Stop \(port.command) on port \(port.port)?"
            alert.informativeText = [
                "Local Monitor didn’t start this process. Stopping it may affect other projects.",
                port.projectName, "PID \(port.pid)", port.workingDirectory
            ].compactMap { $0 }.joined(separator: "\n")
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Stop Process")
            return alert.runModal() == .alertSecondButtonReturn
        }
        if LocalMonitorPreview.showIfRequested(model: model) {
            model.start()
            return
        }
        NotificationService.shared.prepare()
        statusController = StatusBarController(model: model)
        DockIconController.shared.start(model: model)
        model.start()
        UpdateChecker.shared.start()
        if ProcessInfo.processInfo.arguments.contains("--localmonitor-update") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                UpdateSecurity.acknowledgeLaunch()
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model.shutdown()
        guard model.processManager.hasPendingTerminations else { return .terminateNow }
        Task {
            await model.processManager.waitForTerminations()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        DockIconController.shared.stop()
        UpdateChecker.shared.stop()
        model.stop()
    }
}
