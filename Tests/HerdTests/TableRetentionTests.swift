import AppKit
import SwiftUI
import Testing
@testable import Herd

@MainActor @Observable
private final class TableContent {
    var rows: [TableRowItem] = []
    var version = 0
    @ObservationIgnored var trendsDrawn: Set<String> = []
}

private struct TableHost: View {
    let content: TableContent
    let actions: ActionController
    let isTree: Bool

    var body: some View {
        ProcessTableView(
            rows: content.rows, rowsVersion: content.version, selection: .constant(nil), sortOrder: .constant([]), selected: nil, sorting: [],
            onPointerMove: {}, history: drawTrend, trendColumn: .cpu, actions: actions, onOpen: {}, isSearching: false, isTree: isTree
        )
        .equatable()
    }

    private func drawTrend(_ id: String) -> GroupHistory {
        content.trendsDrawn.insert(id)
        return GroupHistory(capacity: 2)
    }
}

// Herd's own table, in a window that is never put on screen.
@MainActor
private final class HostedTable {
    private struct ListReference { weak var list: AnyObject? }

    let content = TableContent()
    private let isTree: Bool
    private let window: NSWindow
    private var lists: [ListReference] = []

    init(isTree: Bool) {
        self.isTree = isTree
        _ = NSApplication.shared
        // History goes to a folder of its own, never the one the installed Herd writes.
        let archive = HistoryArchive(directory: FileManager.default.temporaryDirectory.appending(path: "herd-\(UUID().uuidString)"))
        let host = TableHost(content: content, actions: ActionController(store: MonitorStore(archive: archive)), isTree: isTree)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: host)
    }

    var listsAlive: Int { lists.filter { $0.list != nil }.count }

    func show(_ groups: [AppGroup]) {
        autoreleasepool {
            let rows = isTree ? TreeRowBuilder.rows(for: groups, query: "") : TableRowBuilder.rows(for: groups, query: "")
            lists.append(ListReference(list: unsafeBitCast(rows, to: AnyObject.self)))
            content.rows = rows
            content.version += 1
            settle()
        }
    }

    func outline() throws -> NSOutlineView {
        func find(_ view: NSView) -> NSOutlineView? { view as? NSOutlineView ?? view.subviews.lazy.compactMap(find).first }
        return try #require(window.contentView.flatMap(find))
    }

    func open(row: Int) throws {
        try outline().expandItem(outline().item(atRow: row))
        settle()
    }

    private func settle() {
        window.contentView?.layoutSubtreeIfNeeded()
        OffscreenWindow.waitUntilDrawn()
    }
}

@Suite(.serialized) @MainActor struct TableRetentionTests {
    private func app(_ pid: pid_t, parent: pid_t = 1, processes: Int = 1, cpu: Double = 0) -> AppGroup {
        let members = (0..<processes).map { index in
            GroupedProcess(sample: ProcessSample(
                id: "\(pid + pid_t(index))", pid: pid + pid_t(index), ppid: index == 0 ? parent : pid, responsiblePid: pid, uid: 501, name: "app", path: "/usr/bin/app",
                arguments: ["app"], startTime: nil, cpuPercent: cpu, memoryBytes: 1_000_000, energyWatts: 0, diskReadBps: 0, diskWriteBps: 0,
                netInBps: 0, netOutBps: 0, gpuPercent: 0, threads: 1, isApproximate: false, isSuspended: false
            ), title: "app \(index)", subtitle: nil)
        }
        return AppGroup(
            id: "app-\(pid)", name: "App \(pid)", kind: .apps, bundlePath: "/Applications/App.app", runtime: nil, mainPid: pid,
            processes: members, metrics: members.reduce(Metrics()) { $0 + Metrics($1.sample) }, project: nil
        )
    }

    @Test(arguments: [false, true]) func newAppsDoNotKeepOldLists(isTree: Bool) throws {
        let table = HostedTable(isTree: isTree)
        var apps = (1...10).map { app(pid_t($0 * 10), processes: 2) }
        table.show(apps)
        try table.open(row: 0)
        for index in 11...30 {
            apps.append(app(pid_t(index * 10), processes: 2))
            table.show(apps)
        }
        #expect(try table.outline().numberOfRows == apps.count + (isTree ? 1 : 2))
        // Usually 1, and 2 on macOS 15. A table that leaks them keeps 21.
        #expect(table.listsAlive <= 5)
    }

    @Test func openTreeRowRedrawsWhenOnlyItsChildrenChange() throws {
        let table = HostedTable(isTree: true)
        table.show([app(10), app(20, parent: 10, cpu: 5)])
        try table.open(row: 0)
        table.content.trendsDrawn = []
        table.show([app(10), app(20, parent: 10, cpu: 50)])
        #expect(table.content.trendsDrawn.contains("app-20"))
    }

    @Test func treeRowStaysOpenAfterLeavingTheList() throws {
        let table = HostedTable(isTree: true)
        let apps = [app(10), app(20, parent: 10)]
        table.show(apps)
        try table.open(row: 0)
        table.show([app(30)])
        table.show(apps)
        #expect(try table.outline().numberOfRows == 2)
    }
    @Test func aGroupThatGainsAProcessCanBeOpened() throws {
        let table = HostedTable(isTree: false)
        table.show([app(10)])
        table.show([app(10, processes: 2)])
        try table.open(row: 0)
        #expect(try table.outline().numberOfRows == 3)
        table.show([app(10)])
        #expect(try table.outline().numberOfRows == 1)
    }

    @Test func aProjectWithAnotherInItsChildrenFolderKeepsItsRow() {
        let table = HostedTable(isTree: false)
        let shop = AppGroup.fixture("project:/Users/x/shop", project: "/Users/x/shop", [(.fixture(pid: 10), "server"), (.fixture(pid: 11), "worker")])
        let nested = AppGroup.fixture("project:/Users/x/shop/children", project: "/Users/x/shop/children", [(.fixture(pid: 20), "server")])
        table.show([shop, nested])
        #expect(table.content.trendsDrawn == [shop.id, nested.id])
    }
}
