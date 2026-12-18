import AppKit
import SwiftUI

@main
struct ThunerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    // Everything visible is AppKit-managed (PanelController, AppWindows); SwiftUI needs at least one scene. Its
    // Settings… item (⌘,) would open that empty scene, so it opens ThUNER's own Settings window instead.
    var body: some Scene {
        Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("Settings…") { AppWindows.shared.show(.settings) }
                        .keyboardShortcut(",")
                }
            }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: AppModel?
    private var panel: PanelController?

    /// Quitting (or relaunching for an update) keeps the stream session so far; it carries on if listening starts
    /// again within a couple of minutes.
    func applicationWillTerminate(_ notification: Notification) {
        model?.saveStreamSessionNow()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Demo mode under the real bundle ID would read and change the real settings: refuse.
        if Demo.isOn, !Demo.isSafe {
            let alert = NSAlert()
            alert.messageText = "Demo mode needs its own copy of ThUNER"
            alert.informativeText = "Make one with Scripts/demo.sh, which gives it its own bundle ID and settings."
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        // The activity log first, so what launch says goes after what the last run said.
        ActivityStore.shared.load()
        // Opened from Downloads or the disk image: offer to move to Applications before anything starts.
        if MoveToApplications.offerIfNeeded() { return }
        let model = AppModel()
        self.model = model
        AppModel.current = model
        AppWindows.shared.model = model
        model.notifier.install()
        let panel = PanelController(model: model)
        self.panel = panel
        AppWindows.shared.openPanel = { [weak panel] in panel?.openPanel() }
        if !model.onboardingComplete { AppWindows.shared.show(.welcome) } else { AppWindows.shared.reopenWindows() }
        MatchFileDiagnostic.runIfAsked()
        // `open Thuner.app --args -openSettingsPane streaming`: straight to a settings tab (for checking UI, or a
        // headless Mac over Screen Sharing).
        if let pane = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["openSettingsPane"] as? String,
           let target = SettingsView.Pane(rawValue: pane) {
            AppWindows.shared.showSettings(target)
        }
        if UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["openStreamWindow"] != nil {
            AppWindows.shared.show(.stream)
        }
        if UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["openActivityWindow"] != nil {
            AppWindows.shared.show(.activity)
        }
        if UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["openHistoryWindow"] != nil {
            AppWindows.shared.show(.history)
        }
        if UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["openAboutWindow"] != nil {
            AppWindows.shared.show(.about)
        }
        if UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["openPanel"] != nil {
            panel.openPanel()
        }
    }
}
