import AppKit
import SDImportCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
#if SDIMPORT_MAC_APP_STORE
        if CommandLine.arguments.contains("--cli-host") { return }
#endif
        NSApp.activate()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        ApplicationLifecycleCoordinator.shared.applicationDidBecomeActive()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        ApplicationLifecycleCoordinator.shared.mainWindowWillPresent()
        MainWindowPresenter.present()
        return true
    }
}
