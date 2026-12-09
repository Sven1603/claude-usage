import SwiftUI
import AppKit
import UserNotifications

/// Registers as the notification delegate so alerts present even while the app is
/// frontmost — otherwise macOS silently drops them to Notification Center, which is
/// why "Send Test" (clicked with Settings frontmost) showed nothing.
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    override init() {
        super.init()
        // Set eagerly in init() — in a MenuBarExtra-only app applicationDidFinishLaunching
        // is not reliably called, which left foreground notifications (e.g. Send Test,
        // clicked with Settings frontmost) suppressed while background ones still showed.
        UNUserNotificationCenter.current().delegate = self
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

@main
struct ClaudeUsageApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = UsageModel()
    @StateObject private var sleepGuard = SleepGuard()

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(model: model, sleepGuard: sleepGuard)
        } label: {
            MenuBarLabel(model: model, sleepGuard: sleepGuard)
        }
        .menuBarExtraStyle(.window)

        // Settings window, opened via the dropdown (openWindow(id: "settings")).
        Window("Claude Usage Settings", id: "settings") {
            SettingsView(model: model, sleepGuard: sleepGuard)
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)   // merge the title bar into the icon toolbar

        Window("Usage History", id: "history") {
            HistoryView(history: UsageHistory.shared, model: model)
        }
        .defaultSize(width: 640, height: 460)
    }
}

/// The menu-bar item's label. Also opens Settings once on launch if no one is
/// signed in yet, so first-time users are prompted to log in.
struct MenuBarLabel: View {
    @ObservedObject var model: UsageModel
    @ObservedObject var sleepGuard: SleepGuard
    @Environment(\.openWindow) private var openWindow
    @State private var promptedForLogin = false

    var body: some View {
        HStack(spacing: 2) {
            // The consequence of keep-awake is invisible otherwise, and a Mac that
            // silently stopped sleeping is worth a few pixels of warning.
            if sleepGuard.isOn {
                Image(systemName: "moon.zzz.fill")
            }
            Image(nsImage: ProgressBarImage.make(
                percent: MenuBarView.labelPercent(for: model.state),
                dimmed: MenuBarView.isDimmed(model.state)))
            Text(MenuBarView.labelText(for: model.state))
        }
        .onAppear {
            guard !promptedForLogin else { return }
            promptedForLogin = true
            if !model.isSignedIn {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "settings")
            }
        }
    }
}
