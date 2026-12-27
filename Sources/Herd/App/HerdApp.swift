import AppKit
import SwiftUI
import UserNotifications

@main
struct HerdApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store = AppDelegate.store
    @State private var actions = ActionController(store: AppDelegate.store)
    @AppStorage("showMenuBarExtra") private var showMenuBarExtra = true

    var body: some Scene {
        Window("Herd", id: "main") {
            RootView()
                .herdStyle()
                .capturesMainWindowOpener()
                .environment(store)
                .environment(actions)
                .environment(AppDelegate.remote)
                .environment(\.historySamples, store.windowInterval.historySamples)
                .frame(minWidth: 960, minHeight: 540)
                .task { store.start() }
        }
        .defaultSize(width: 1280, height: 780)
        .commands { HerdCommands(store: store) }

        MenuBarExtra(isInserted: $showMenuBarExtra) {
            MenuBarView()
                .herdStyle()
                .environment(store)
                .environment(actions)
                .environment(\.historySamples, store.historySamples)
                .task { store.start() }
        } label: {
            MenuBarLabel(store: store)
        }
        .menuBarExtraStyle(.window)

        WindowGroup("Process Info", id: "process-info", for: String.self) { $processID in
            ProcessInfoView(processID: processID)
                .herdStyle()
                .capturesMainWindowOpener()
                .environment(store)
                .environment(actions)
                .environment(\.historySamples, store.historySamples)
        }
        .defaultSize(width: 560, height: 640)
        .restorationBehavior(.disabled)
        .commandsRemoved()
        // Otherwise a herdapp:// link would also open an empty Process Info window.
        .handlesExternalEvents(matching: [])

        Window("Herd Mini", id: "mini") {
            MiniMonitorView()
                .herdStyle()
                .capturesMainWindowOpener()
                .environment(store)
                .environment(\.historySamples, store.historySamples)
        }
        .windowLevel(.floating)
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        .defaultPosition(.topTrailing)
        .restorationBehavior(.disabled)

        Settings {
            SettingsView()
                .herdStyle()
                .capturesMainWindowOpener()
                .environment(store)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    @MainActor static let store = MonitorStore()
    @MainActor static let remote = RemoteMonitor()
    static let remoteServer = RemoteStatsServer {
        guard let system = await MainActor.run(body: { store.latestSystem }) else { return nil }
        return RemoteStats(system: system, name: RemoteStats.computerName, disk: RemoteStats.startupDisk())
    }

    @MainActor static let mcpTools = MCPTools(store: store, remote: remote)
    static let mcpServer = MCPSocketServer { request, caller in await mcpTools.respond(to: request, caller: caller) }

    // Sampling has to start even when no window opens at launch, because the menu bar label needs live numbers.
    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        PauseLedger.resumeAll()
        MainActor.assumeIsolated {
            Self.store.start()
            Self.store.alerts.requestAuthorization()
            Self.remote.start()
        }
        Self.remoteServer.configure(
            sharesStats: UserDefaults.standard.bool(forKey: RemoteMonitor.shareKey),
            acceptsReports: UserDefaults.standard.bool(forKey: ReportedBatteries.enabledKey)
        )
        Self.mcpServer.configure(isEnabled: MCPSettings.isEnabled)
        Task.detached { await RootHelper.shared.reregisterIfResigned() }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let action = response.actionIdentifier
        let userInfo = response.notification.request.content.userInfo
        let groupID = userInfo[AlertAction.groupKey] as? String
        let processIDs = userInfo[AlertAction.processesKey] as? [String] ?? []
        await MainActor.run {
            guard let groupID else {
                MainWindowOpener.open()
                return
            }
            switch action {
            case AlertAction.ignore:
                AlertSettings.ignore(groupID)
            case AlertAction.quit:
                // When nothing the alert was about is left, Herd opens on what is running there now instead of stopping it.
                guard let group = Self.store.liveGroup(id: groupID),
                      let target = AlertAction.quitTarget(in: group, processIDs: processIDs),
                      ProcessActions.perform(.quit, on: target).succeeded > 0 else { fallthrough }
            default:
                Self.store.requestedSelection = groupID
                MainWindowOpener.open()
            }
        }
    }

    // herdapp:// links, from Shortcuts, launchers or `open` in a terminal.
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            for url in urls { HerdLink(url)?.open(in: Self.store) }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        PauseLedger.resumeAll()
        Self.remoteServer.configure(sharesStats: false, acceptsReports: false)
        Self.mcpServer.configure(isEnabled: false)
        MainActor.assumeIsolated {
            Self.remote.stop()
            Self.store.stop()
            Self.store.saveHistory()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !UserDefaults.standard.bool(forKey: "showMenuBarExtra") && UserDefaults.standard.object(forKey: "showMenuBarExtra") != nil
    }
}

struct HerdCommands: Commands {
    let store: MonitorStore
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Button("Show Floating Window") { openWindow(id: "mini") }
                .keyboardShortcut("f", modifiers: [.command, .option])
            Button(store.isPaused ? "Resume Updates" : "Pause Updates") { store.isPaused.toggle() }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(!store.isMainWindowOpen)
            Button("Refresh Now") { store.refreshNow() }
                .keyboardShortcut("r")
        }
    }
}
