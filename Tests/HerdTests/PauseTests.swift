import AppKit
import SwiftUI
import Testing
@testable import Herd

@MainActor
@Suite(.serialized) struct PauseTests {
    private let store = MonitorStore.fixture()
    private let start = Date()

    private func app(cpu: Double) -> AppGroup {
        .fixture("bundle:editor", bundle: "/Applications/Editor.app", main: 500, [(.fixture(pid: 500, name: "Editor", cpu: cpu), "Editor")])
    }

    private func show(cpu: Double, after seconds: TimeInterval) {
        store.show([app(cpu: cpu)], cpu: cpu / 100, at: start.addingTimeInterval(seconds))
    }

    @Test func theMenuBarOtherMacsAndAssistantsStayLiveWhilePaused() {
        show(cpu: 10, after: 0)
        store.isPaused = true
        show(cpu: 80, after: 2)
        #expect(store.headline.cpu == 0.8)
        #expect(store.latestSystem?.cpuTotal == 0.8)
        #expect(store.mcpSnapshot?.groups.first?.metrics.cpu == 80)
        #expect(store.liveGroups.first?.metrics.cpu == 80)
        #expect(store.liveSystem.cpuTotal == 0.8)
        #expect(store.liveSystemHistory.cpu.latest > 0.7)
    }

    @Test func everythingTheMainWindowShowsStandsStillUntilResumed() {
        show(cpu: 10, after: 0)
        show(cpu: 20, after: 2)
        store.isPaused = true
        for tick in 2...20 { show(cpu: 80, after: Double(tick) * 2) }
        #expect(store.groups.first?.metrics.cpu == 20)
        #expect(store.group(id: "bundle:editor")?.metrics.cpu == 20)
        #expect(store.system.cpuTotal == 0.2)
        #expect(store.projectActivity.date == start.addingTimeInterval(2))
        #expect(store.systemHistory.cpu.values.count == 1)
        #expect(store.history(for: "bundle:editor").cpu.values == [20])
        #expect(store.currentHistory(for: "bundle:editor").cpu.values == [20])
        #expect(store.windowArchive.points(in: .fiveMinutes).count == 1)
        #expect(store.windowArchive.appUsageToday.first?.cpuSeconds == 0.4)

        store.isPaused = false
        #expect(store.groups.first?.metrics.cpu == 80)
        #expect(store.system.cpuTotal == 0.8)
        #expect(store.history(for: "bundle:editor").cpu.values.count == 20)
        #expect(store.windowArchive.points(in: .fiveMinutes).count == 20)
    }

    // Rows aren't published while something covers the window, but the numbers above them are.
    @Test func pausingACoveredWindowFreezesEverythingAtOneMoment() {
        show(cpu: 1, after: 0)
        var system = SystemSnapshot()
        system.cpuUser = 0.9
        store.apply(Frame(date: start.addingTimeInterval(2), elapsed: 2, system: system, groups: [app(cpu: 90)], processCount: 1), recordsHistory: true)
        store.isPaused = true
        #expect(store.system.cpuTotal == 0.9)
        #expect(store.groups.first?.metrics.cpu == 90)
    }

    // The table takes new rows only every few seconds, so without a pause its rows can be behind the header.
    @Test func theTableStandsAtTheSameMomentAsTheHeaderWhilePaused() throws {
        let suite = FileManager.default.temporaryDirectory.path + "/herd-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        show(cpu: 1, after: 0)
        let window = OffscreenWindow(
            ContentView().environment(store).environment(ActionController(store: store)).defaultAppStorage(defaults).frame(width: 1000, height: 600)
        )
        #expect(window.spokenText.contains("1.0%"))
        show(cpu: 40, after: 1)
        store.isPaused = true
        #expect(window.spokenText.contains("40%"))
        store.show([app(cpu: 30)], cpu: 0.3, at: start.addingTimeInterval(2), forced: true)
        #expect(window.spokenText.contains("30%"))
    }

    // Unplugging switches Automatic from a reading every second to one every 5 seconds.
    @Test func thePausedGraphsKeepTheirTimeScaleWhenTheIntervalChanges() {
        store.use(.precise)
        for tick in 0..<200 { show(cpu: tick < 10 ? 300 : 5, after: Double(tick)) }
        store.isPaused = true
        store.use(.efficient)
        let panel = InspectorView(groupID: "bundle:editor", processID: nil).frame(width: 340, height: 900)
        let text = OffscreenWindow(panel.environment(store).environment(ActionController(store: store))).spokenText
        #expect(text.contains("Peak 300%"))
        #expect(store.windowInterval == .fast)
        store.isPaused = false
        #expect(store.windowInterval == .relaxed)
    }

    // Refresh Now takes a frame outside the usual rhythm.
    @Test func refreshNowMovesAPausedWindowOnWithoutResumingIt() {
        show(cpu: 10, after: 0)
        store.isPaused = true
        store.show([app(cpu: 60)], cpu: 0.6, at: start.addingTimeInterval(1), forced: true)
        show(cpu: 80, after: 2)
        #expect(store.isPaused)
        #expect(store.groups.first?.metrics.cpu == 60)
        #expect(store.system.cpuTotal == 0.6)
    }

    @Test func closingTheWindowIsReportedApartFromHidingIt() {
        _ = NSApplication.shared
        var closes = 0
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 10, height: 10), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Color.clear.background(WindowVisibilityReader(onChange: { _ in }, onClose: { closes += 1 })))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        #expect(closes == 0)
        window.close()
        #expect(closes == 1)
    }

    @Test(arguments: [true, false]) func aWindowClosedAndShownAgainAtOnceCountsAsVisible(isShownAgain: Bool) async throws {
        _ = NSApplication.shared
        var visible: Bool?
        let window = UncoveredWindow(contentRect: CGRect(x: 0, y: 0, width: 10, height: 10), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Color.clear.background(WindowVisibilityReader { visible = $0 }))
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(20))
        #expect(visible == true)
        window.close()
        #expect(visible == false)
        window.isShown = isShownAgain
        try await Task.sleep(for: .milliseconds(20))
        #expect(visible == isShownAgain)
    }

    @Test func closingTheMainWindowResumesIt() {
        show(cpu: 10, after: 0)
        store.isMainWindowOpen = true
        store.isPaused = true
        store.isMainWindowOpen = false
        #expect(!store.isPaused)
    }

    @Test func historyKeepsRecordingWhilePaused() {
        show(cpu: 10, after: 0)
        store.isPaused = true
        for tick in 1...5 { show(cpu: 80, after: Double(tick) * 2) }
        #expect(store.archive.points(in: .fiveMinutes).count == 5)
    }

    @Test func alertsStillFireWhilePaused() {
        show(cpu: 10, after: 0)
        store.isPaused = true
        for tick in 1...100 { show(cpu: 200, after: Double(tick) * 2) }
        #expect(store.alerts.recent.contains { $0.key == "cpu:bundle:editor" })
    }
}

// A window macOS never reports as covered, whatever is on the screen the test runs on.
private final class UncoveredWindow: NSWindow {
    var isShown = true
    override var isVisible: Bool { isShown }
    override var occlusionState: NSWindow.OcclusionState { .visible }
}

// A paused window can show rows whose processes ended long ago.
@MainActor
@Suite(.serialized) struct FrozenRowActionTests {
    private let store = MonitorStore.fixture()
    private let old: Sleeper
    private let new: Sleeper
    private let actions: ActionController

    init() throws {
        old = try Sleeper()
        new = try Sleeper()
        actions = ActionController(store: store)
    }

    private func project(_ members: [Sleeper]) throws -> AppGroup {
        .fixture("shop", project: "/Users/x/shop", try members.map { (try $0.sample(), "server \($0.pid)") })
    }

    private func app(_ members: [Sleeper], helper: pid_t? = nil) throws -> AppGroup {
        let helpers = try [helper].compactMap(\.self).map { (try ProcessSample.running($0, name: "Helper"), "Helper") }
        return .fixture(
            "bundle:editor", bundle: "/Applications/Editor.app", main: members[0].pid,
            try members.map { (try $0.sample(name: "Editor", path: "/Applications/Editor.app/Contents/MacOS/Editor"), "Editor") } + helpers
        )
    }

    private func pausedRow() throws -> TableRowItem {
        try #require(TableRowBuilder.rows(for: store.groups, query: "").first)
    }

    @Test func quittingAProjectLeavesWhatStartedAfterThePause() throws {
        store.show([try project([old])])
        store.isPaused = true
        store.show([try project([old, new])])
        actions.request(.quit, on: try pausedRow())
        #expect(old.exits(within: 2))
        #expect(new.wasLeftAlone())
        #expect(actions.toast == "Asked 1 shop process to quit")
    }

    // The menu bar list stays live, so what it names is the project as it runs now.
    @Test func theMenuBarEndsTheProjectItListsWhileTheWindowIsPaused() throws {
        store.show([try project([old])])
        store.isPaused = true
        store.show([try project([old, new])])
        actions.runConfirmed(.forceQuit, on: try #require(store.liveGroups.first))
        #expect(old.exits(within: 2))
        #expect(new.exits(within: 2))
    }

    @Test func theMenuBarLeavesWhatStartedWhileItAsked() throws {
        store.show([try project([old])])
        let asked = try #require(store.liveGroups.first)
        store.show([try project([old, new])])
        actions.runConfirmed(.forceQuit, on: asked)
        #expect(old.exits(within: 2))
        #expect(new.wasLeftAlone())
    }

    @Test func quittingAnAppThatWasReopenedSinceThePauseDoesNothing() throws {
        store.show([try app([old])])
        store.isPaused = true
        store.show([try app([new])])
        actions.request(.quit, on: try pausedRow())
        #expect(actions.toast == "bundle:editor has already exited.")
        #expect(new.wasLeftAlone())
    }

    @Test func pausingAnAppStillReachesTheHelpersItStartedSince() throws {
        let (main, helper) = try Sleeper.withChild()
        store.show([try app([main])])
        store.isPaused = true
        store.show([try app([main], helper: helper)])
        actions.request(.suspend, on: try pausedRow())
        actions.confirm()
        #expect(main.isStopped)
        #expect(KernelProcessList.process(helper)?.isStopped == true)
        kill(helper, SIGKILL)
    }

    // `open -n` starts a second copy, and macOS lists the newest first.
    @Test(arguments: [ProcessAction.quit, .forceQuit]) func aCopyOfAnAppOpenedSinceThePauseIsLeftAlone(action: ProcessAction) throws {
        let copies = try [Sleeper.unbundledApp(), Sleeper.unbundledApp()]
        store.show([try app([copies[0]])])
        store.isPaused = true
        store.show([try app([copies[1], copies[0]])])
        actions.request(action, on: try pausedRow())
        actions.confirm()
        #expect(action == .quit ? copies[0].quitItself(within: 3) : copies[0].exits(within: 2))
        #expect(copies[1].wasLeftAlone())
    }

    @Test func quittingTheMainProcessOfAnAppLeavesACopyOpenedSinceThePause() throws {
        let copies = try [Sleeper.unbundledApp(), Sleeper.unbundledApp()]
        store.show([try app([copies[0], old])])
        store.isPaused = true
        store.show([try app([copies[1], copies[0], old])])
        actions.request(.quit, on: try #require(try pausedRow().children?.first { $0.pid == copies[0].pid }))
        #expect(copies[0].quitItself(within: 3))
        #expect(copies[1].wasLeftAlone())
    }

    // Each run of a command-line tool that comes in a bundle, such as Claude Code, is a session of its own.
    @Test(arguments: [ProcessAction.quit, .forceQuit]) func aSessionStartedSinceThePauseIsLeftAlone(action: ProcessAction) throws {
        store.show([try app([old])])
        store.isPaused = true
        store.show([try app([new, old])])
        actions.request(action, on: try pausedRow())
        actions.confirm()
        #expect(old.exits(within: 2))
        #expect(new.wasLeftAlone())
        #expect(actions.toast == action.doneMessage("1 bundle:editor process"))
    }

    // Copies in different folders share a bundle ID, so all but one have their folder added to their group ID.
    private func copy(_ process: Sleeper, in folder: String, id: String = "bundle:editor") throws -> AppGroup {
        let sample = try process.sample(name: "Editor", path: "\(folder)/Editor.app/Contents/MacOS/Editor")
        return .fixture(id, bundle: "\(folder)/Editor.app", main: process.pid, [(sample, "Editor")])
    }

    @Test(arguments: [ProcessAction.quit, .forceQuit]) func aCopyOpenedFromAnotherFolderDoesNotTakeThePlaceOfTheOneShown(action: ProcessAction) throws {
        store.show([try copy(old, in: "/Users/x")])
        store.isPaused = true
        store.show([try copy(new, in: "/Applications"), try copy(old, in: "/Users/x", id: "bundle:editor|/Users/x/Editor.app")])
        actions.request(action, on: try pausedRow())
        actions.confirm()
        #expect(old.exits(within: 2))
        #expect(new.wasLeftAlone())
    }

    @Test func forceQuitStillReachesACopyWhenTheOtherQuitsWhileItAsks() throws {
        store.show([try copy(new, in: "/Applications"), try copy(old, in: "/Users/x", id: "bundle:editor|/Users/x/Editor.app")])
        actions.request(.forceQuit, on: try #require(store.groups.last))
        store.show([try copy(old, in: "/Users/x")])
        actions.confirm()
        #expect(old.exits(within: 2))
    }

    @Test func stopLeftoversSkipsAToolThatHasBecomeBusySinceThePause() throws {
        let start = Date()
        func show(_ minutes: Double, cpu: Double) throws {
            let tools = try [old, new].map { (tool: Sleeper) in orphan(try tool.sample(cpu: tool === old ? cpu : 0)) }
            store.show([.fixture("shop", project: "/Users/x/shop", tools.map { ($0, "server \($0.pid)") })], at: start.addingTimeInterval(minutes * 60))
        }
        for tick in 0...80 { try show(Double(tick) * 0.4, cpu: 0) }
        store.isPaused = true
        for tick in 81...90 { try show(Double(tick) * 0.4, cpu: 60) }
        let page = ProjectInsights.report(groups: store.groups, ledger: store.projectActivity).leftovers
        #expect(page.count == 2)
        actions.stopLeftovers(page.filter { $0.root.pid == old.pid })
        #expect(actions.toast == "Nothing is safe to stop right now.")
        actions.stopLeftovers(page)
        #expect(actions.toast == "Asked 1 leftover to quit")
        #expect(new.exits(within: 2))
        #expect(old.wasLeftAlone())
    }

    // The app that started it, whose pid is above the highest one macOS hands out, has quit.
    private func orphan(_ sample: ProcessSample) -> ProcessSample {
        ProcessSample(
            id: sample.id, pid: sample.pid, ppid: 1, responsiblePid: 4_000_000, uid: sample.uid, name: sample.name, path: sample.path,
            arguments: sample.arguments, startTime: sample.startTime, cpuPercent: sample.cpuPercent, memoryBytes: 0, energyWatts: 0,
            diskReadBps: 0, diskWriteBps: 0, netInBps: 0, netOutBps: 0, gpuPercent: 0, threads: 1, isApproximate: false, isSuspended: false
        )
    }

    // macOS hands a finished process's pid to a new one, so the row's pid can belong to a stranger.
    @Test func aReusedPidIsNotQuit() throws {
        let earlier = ProcessSample.fixture(pid: new.pid, start: Date(timeIntervalSinceNow: -3_600))
        let other = try old.sample()
        store.show([.fixture("shop", project: "/Users/x/shop", [(earlier, "server"), (other, "worker")])])
        store.isPaused = true
        let row = try #require(try pausedRow().children?.first { $0.pid == new.pid })
        store.show([.fixture("shop", project: "/Users/x/shop", [(try new.sample(), "server"), (other, "worker")])])
        actions.request(.quit, on: row)
        #expect(actions.toast == "node has already exited.")
        #expect(new.wasLeftAlone())
    }
}
