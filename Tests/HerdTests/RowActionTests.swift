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

    @Test func pausingAStackPausesOnlyTheStack() throws {
        actions.request(.suspend, on: try stack())
        actions.confirm()
        #expect(workers.allSatisfy { $0.isStopped })
        #expect(!server.isStopped)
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
