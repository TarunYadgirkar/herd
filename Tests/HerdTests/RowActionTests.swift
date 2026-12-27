import Foundation
import Testing
@testable import Herd

@MainActor
@Suite(.serialized) struct RowActionTests {
    private let store = MonitorStore.fixture()
    private let workers: [Sleeper]
    private let server: Sleeper
    private let project: AppGroup
    private let actions: ActionController

    init() throws {
        workers = [try Sleeper(), try Sleeper()]
        server = try Sleeper()
        project = .fixture("shop", project: "/Users/x/shop", try workers.map { (try $0.sample(), "jest") } + [(try server.sample(), "vite")])
        actions = ActionController(store: store)
        store.show([project])
    }

    private func row(query: String = "") throws -> TableRowItem {
        try #require(TableRowBuilder.rows(for: [project], query: query).first)
    }

    private func stack() throws -> TableRowItem {
        try #require(try row().children?.first { $0.role == .cluster })
    }

    @Test func quittingAStackLeavesTheRestOfTheProjectRunning() throws {
        actions.request(.quit, on: try stack())
        #expect(workers.allSatisfy { $0.exits(within: 2) })
        #expect(server.wasLeftAlone())
    }

    @Test func quittingAProjectASearchNarrowedToOneProcessQuitsOnlyThatOne() throws {
        actions.request(.quit, on: try row(query: "vite"))
        #expect(server.exits(within: 2))
        #expect(workers[0].wasLeftAlone())
    }

    @Test func quittingAProjectASearchNarrowedToAStackQuitsOnlyTheStack() throws {
        actions.request(.quit, on: try row(query: "jest"))
        #expect(workers.allSatisfy { $0.exits(within: 2) })
        #expect(server.wasLeftAlone())
    }

    @Test func quittingAWholeProjectStillQuitsAllOfIt() throws {
        #expect(try row().part == nil)
        actions.request(.quit, on: try row())
        #expect((workers + [server]).allSatisfy { $0.exits(within: 2) })
    }

    @Test func forceQuitOnAStackAsksAboutAndEndsOnlyTheStack() throws {
        actions.request(.forceQuit, on: try stack())
        let pending = try #require(actions.pending)
        #expect(pending.title == "Force Quit 2 jest processes?")
        #expect(workers.allSatisfy { pending.message.contains("jest (\($0.pid))") })
        #expect(!pending.message.contains("\(server.pid)"))
        actions.confirm()
        #expect(workers.allSatisfy { $0.exits(within: 2) })
        #expect(server.wasLeftAlone())
    }

    // The first worker ended before the newest reading, the way it does behind a paused window. The second ends after it.
    @Test func actingOnAStackSaysHowManyProcessesWereReached() throws {
        let extra = try Sleeper()
        let shown = AppGroup.fixture("shop", project: "/Users/x/shop", project.processes.map { ($0.sample, $0.title) } + [(try extra.sample(), "jest")])
        store.show([shown])
        let stack = try #require(TableRowBuilder.rows(for: [shown], query: "").first?.children?.first { $0.role == .cluster })
        #expect(stack.count == 3)
        workers.forEach { kill($0.pid, SIGKILL) }
        #expect(workers.allSatisfy { $0.exits(within: 2) })
        store.show([.fixture("shop", project: "/Users/x/shop", shown.processes.filter { $0.sample.pid != workers[0].pid }.map { ($0.sample, $0.title) })])
        actions.request(.quit, on: stack)
        #expect(actions.toast == "Asked 1 jest process to quit")
        #expect(extra.exits(within: 2))
    }

    @Test func pausingAStackPausesOnlyTheStack() throws {
        actions.request(.suspend, on: try stack())
        actions.confirm()
        #expect(workers.allSatisfy { $0.isStopped })
        #expect(!server.isStopped)
    }

    // Tools started by different sessions share one group, so Herd can't tell which of them are still needed.
    @Test func quittingSeveralUnrelatedProcessesAsksFirst() throws {
        let mixed = AppGroup.fixture("Node (via Claude)", runtime: .node, project.processes.map { ($0.sample, $0.title) })
        store.show([mixed])
        let whole = try #require(TableRowBuilder.rows(for: [mixed], query: "").first)
        let searched = try #require(TableRowBuilder.rows(for: [mixed], query: "jest").first)
        for row in [try #require(whole.children?.first { $0.role == .cluster }), searched] {
            actions.pending = nil
            actions.request(.quit, on: row)
            let pending = try #require(actions.pending)
            #expect(workers.allSatisfy { pending.message.contains("jest (\($0.pid))") })
            #expect(!pending.message.contains("\(server.pid)"))
        }
        #expect(workers.allSatisfy { !$0.exits(within: 0.3) })
        actions.confirm()
        #expect(workers.allSatisfy { $0.exits(within: 2) })
        #expect(server.wasLeftAlone())
    }

    @Test func quittingOneCopyOfAProgramWithoutABundleQuitsThatCopy() throws {
        let copies = try [Sleeper.unbundledApp(), Sleeper.unbundledApp()]
        let main = try #require(copies.min { $0.pid < $1.pid })
        let other = try #require(copies.max { $0.pid < $1.pid })
        let group = AppGroup.fixture("viewer", main: main.pid, try copies.map { (try $0.sample(name: "viewer"), "viewer") })
        store.show([group])
        #expect(ProcessActions.hasRunningApp(group))
        let row = try #require(TableRowBuilder.rows(for: [group], query: "").first?.children?.first { $0.pid == main.pid })
        actions.request(.quit, on: row)
        #expect(main.exits(within: 2))
        #expect(!other.exits(within: 0.3))
    }

    @Test func aWorkerRestartedWhileForceQuitAsksIsEndedToo() throws {
        let (supervisor, worker) = try Sleeper.withChild()
        store.show([try shop([supervisor.pid, workers[0].pid])])
        actions.request(.forceQuit, on: try #require(store.groups.first))
        store.show([try shop([supervisor.pid, worker])])
        actions.confirm()
        #expect(supervisor.exits(within: 2))
        #expect(isGone(worker))
    }

    // The table can hold a row for a few seconds after a newer reading arrives.
    @Test func quittingFromARowOneUpdateBehindReachesWhatTheProjectHasStartedSince() throws {
        let (supervisor, worker) = try Sleeper.withChild()
        let behind = try #require(TableRowBuilder.rows(for: [try shop([supervisor.pid])], query: "").first)
        store.show([try shop([supervisor.pid, worker, workers[0].pid])])
        actions.request(.quit, on: behind)
        #expect(supervisor.exits(within: 2))
        #expect(isGone(worker))
        #expect(workers[0].wasLeftAlone())
    }

    @Test func aProgramThatTookThePlaceOfTheOneForceQuitAsksAboutIsLeftAlone() throws {
        store.show([try shop([workers[0].pid])])
        actions.request(.forceQuit, on: try #require(store.groups.first))
        store.show([try shop([workers[1].pid])])
        actions.confirm()
        #expect(actions.toast == "shop has already exited.")
        #expect(workers[1].wasLeftAlone())
    }

    private func shop(_ pids: [pid_t]) throws -> AppGroup {
        .fixture("shop", project: "/Users/x/shop", try pids.map { (try .running($0), "server \($0)") })
    }

    private func isGone(_ pid: pid_t) -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while kill(pid, 0) == 0, Date() < deadline { usleep(10_000) }
        return kill(pid, 0) != 0
    }

    private func editor(_ pids: [pid_t], regular: Bool = true) throws -> AppGroup {
        let samples = try pids.map { try ProcessSample.running($0, name: "Editor", path: "/Applications/Editor.app/Contents/MacOS/Editor") }
        return try #require(AppGrouper().group(samples, regularAppPids: regular ? Set(pids) : []).first)
    }

    // A tree row shows one process, and the other runs of a bundled command-line tool have rows of their own.
    @Test func quittingOneSessionInTheTreeLeavesTheOthersRunning() throws {
        let group = try editor((workers + [server]).map(\.pid), regular: false)
        store.show([group])
        actions.request(.quit, on: try #require(TreeRowBuilder.rows(for: [group], query: "").first { $0.pid == group.mainPid }))
        let sessions = workers + [server]
        #expect(try #require(sessions.first { $0.pid == group.mainPid }).exits(within: 2))
        #expect(sessions.filter { $0.pid != group.mainPid }.allSatisfy { $0.wasLeftAlone() })
    }

    @Test func aTreeRowStillStandsForAnAppWithOneCopyOpen() throws {
        let main = ProcessSample.fixture(pid: 500, path: "/Applications/Bar.app/Contents/MacOS/Bar")
        let helper = ProcessSample.fixture(pid: 501, path: "/Applications/Bar.app/Contents/Helpers/Helper")
        let groups = AppGrouper().group([main, helper], regularAppPids: [])
        #expect(TreeRowBuilder.rows(for: groups, query: "").first { $0.pid == 500 }?.role == .group)
    }

    @Test func theSecondCopyOfAnAppIsAskedToQuitToo() throws {
        let copies = try [Sleeper.unbundledApp(), Sleeper.unbundledApp()]
        let group = try editor(copies.map(\.pid))
        store.show([group])
        #expect(group.mainPid == copies[0].pid)
        actions.request(.quit, on: try #require(TreeRowBuilder.rows(for: [group], query: "").first { $0.pid == copies[1].pid }))
        #expect(copies[1].quitItself(within: 3))
        #expect(copies[0].wasLeftAlone())
    }

    @Test func quittingOneCopyOfAnAppLeavesAnotherPaused() throws {
        let copies = try [Sleeper.unbundledApp(), Sleeper.unbundledApp()]
        kill(copies[1].pid, SIGSTOP)
        while !copies[1].isStopped { usleep(10_000) }
        let group = try editor(copies.map(\.pid))
        store.show([group])
        actions.request(.quit, on: group)
        #expect(copies[0].quitItself(within: 3))
        #expect(copies[1].isStopped)
    }

    // macOS starts a login item itself, so nothing leads from it back to the app.
    @Test func quittingAPausedAppResumesItsLoginItem() throws {
        let app = try Sleeper.unbundledApp()
        for pid in [app.pid, server.pid] { kill(pid, SIGSTOP) }
        while !app.isStopped || !server.isStopped { usleep(10_000) }
        let main = try app.sample(name: "Editor", path: "/Applications/Editor.app/Contents/MacOS/Editor")
        let agent = try server.sample(name: "Agent", path: "/Applications/Editor.app/Contents/Library/LoginItems/Agent.app/Contents/MacOS/Agent")
        let group = try #require(AppGrouper().group([main, agent], regularAppPids: [app.pid]).first)
        store.show([group])
        actions.request(.quit, on: group)
        #expect(app.quitItself(within: 3))
        #expect(!server.isStopped)
    }

    @Test func anAppPausedSinceTheLastReadingStillQuits() throws {
        let app = try Sleeper.unbundledApp()
        store.show([try editor([app.pid])])
        let group = try #require(store.groups.first)
        actions.request(.suspend, on: group)
        actions.confirm()
        #expect(app.isStopped)
        #expect(!group.isSuspended)
        actions.request(.quit, on: group)
        #expect(app.quitItself(within: 3))
    }

    @Test func aRowStandsForTheProcessesItShows() throws {
        #expect(try Set(stack().members.map(\.sample.pid)) == Set(workers.map(\.pid)))
        #expect(try row(query: "vite").members.map(\.sample.pid) == [server.pid])
        #expect(try row().members.count == 3)
        let tree = TreeRowBuilder.rows(for: [project], query: "vite")
        #expect(tree.map(\.members.count) == [1])
    }

    @Test func aLongListOfProcessesIsCutShort() {
        let items = (1...20).map { LabeledProcess(sample: .fixture(pid: pid_t(1_000 + $0)), label: "worker") }
        let message = PendingAction(action: .forceQuit, processes: items, title: "20 worker processes").message
        #expect(message.split(separator: "\n").count == 10)
        #expect(message.hasSuffix("and 12 more"))
    }
}
