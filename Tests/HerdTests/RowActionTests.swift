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
        #expect(!server.exits(within: 0.3))
    }

    @Test func quittingAProjectASearchNarrowedToOneProcessQuitsOnlyThatOne() throws {
        actions.request(.quit, on: try row(query: "vite"))
        #expect(server.exits(within: 2))
        #expect(!workers[0].exits(within: 0.3))
    }

    @Test func quittingAProjectASearchNarrowedToAStackQuitsOnlyTheStack() throws {
        actions.request(.quit, on: try row(query: "jest"))
        #expect(workers.allSatisfy { $0.exits(within: 2) })
        #expect(!server.exits(within: 0.3))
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
        #expect(!server.exits(within: 0.3))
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
        #expect(!server.exits(within: 0.3))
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
        store.show([part([server, workers[0]])])
        actions.request(.forceQuit, on: try row(of: [server, workers[0]]))
        store.show([part([server, workers[1]])])
        actions.confirm()
        #expect(server.exits(within: 2))
        #expect(workers[1].exits(within: 2))
    }

    // The table can hold a row for a few seconds after a newer reading arrives.
    @Test func quittingFromARowOneUpdateBehindReachesTheWholeProject() throws {
        let behind = try row(of: [server])
        store.show([part([server, workers[1]])])
        actions.request(.quit, on: behind)
        #expect(server.exits(within: 2))
        #expect(workers[1].exits(within: 2))
    }

    private func part(_ members: [Sleeper]) -> AppGroup {
        let pids = members.map(\.pid)
        return .fixture("shop", project: "/Users/x/shop", project.processes.filter { pids.contains($0.sample.pid) }.map { ($0.sample, $0.title) })
    }

    private func row(of members: [Sleeper]) throws -> TableRowItem {
        try #require(TableRowBuilder.rows(for: [part(members)], query: "").first)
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
