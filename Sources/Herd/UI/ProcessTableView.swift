import AppKit
import SwiftUI

struct ProcessTableView: View, Equatable {
    let rows: [TableRowItem]
    let rowsVersion: Int
    @Binding var selection: TableRowItem.ID?
    @Binding var sortOrder: [KeyPathComparator<TableRowItem>]
    let selected: TableRowItem.ID?
    let sorting: [KeyPathComparator<TableRowItem>]
    let onPointerMove: () -> Void
    let history: (String) -> GroupHistory
    let trendColumn: MetricColumn
    let actions: ActionController
    let onOpen: () -> Void

    let isSearching: Bool
    var isTree = false

    // Closures and bindings are rebuilt every pass, so the table is re-evaluated only when what it shows could differ.
    nonisolated static func == (lhs: ProcessTableView, rhs: ProcessTableView) -> Bool {
        lhs.rowsVersion == rhs.rowsVersion
            && lhs.selected == rhs.selected
            && lhs.sorting == rhs.sorting
            && lhs.trendColumn == rhs.trendColumn
            && lhs.isSearching == rhs.isSearching
            && lhs.isTree == rhs.isTree
    }

    // Automatic sizing is switched off below, so this has to fit one line of table text plus the heat cell's inset.
    private static let rowHeight: CGFloat = 26

    @AppStorage("processTableColumns.v2") private var columnStorage = Data()
    @State private var columnCustomization = TableColumnCustomization<TableRowItem>()
    @State private var expanded: Set<String> = []
    @State private var collapsedWhileSearching: Set<String> = []
    @State private var rowBoxes = RowBoxes()

    var body: some View {
        table
            .tableStyle(.inset(alternatesRowBackgrounds: false))
            .environment(\.defaultMinListRowHeight, Self.rowHeight)
            .onContinuousHover { phase in
                if case .active = phase { onPointerMove() }
            }
            .contextMenu(forSelectionType: TableRowItem.ID.self) { ids in
                RowMenu(rows: resolve(ids), actions: actions)
            } primaryAction: { ids in
                guard !ids.isEmpty else { return }
                onOpen()
            }
            .background(FixedRowHeight(refresh: rowsVersion))
            .onDeleteCommand(perform: quitSelection)
            .onAppear(perform: restoreColumns)
            .onChange(of: columnCustomization) { _, customization in
                columnStorage = (try? JSONEncoder().encode(customization)) ?? Data()
            }
            .onChange(of: isSearching) { collapsedWhileSearching = [] }
    }

    // SwiftUI keeps the row closures for as long as the boxes, so they must not capture self, which holds all the rows.
    @ViewBuilder
    private var table: some View {
        if isTree {
            let expanded = $expanded
            Table(of: TableRowItem.self, selection: $selection, sortOrder: $sortOrder, columnCustomization: $columnCustomization) {
                columns
            } rows: {
                ForEach(rowBoxes.updated(with: rows)) { TreeRow(item: $0.item, children: $0.children, expanded: expanded) }
            }
        } else {
            let isSearching = isSearching
            let toggled = isSearching ? $collapsedWhileSearching : $expanded
            Table(of: TableRowItem.self, selection: $selection, sortOrder: $sortOrder, columnCustomization: $columnCustomization) {
                columns
            } rows: {
                ForEach(rowBoxes.updated(with: rows)) { row in
                    if let children = row.children {
                        let isOpen = Self.expansion(row.item.id, toggled: toggled, isSearching: isSearching)
                        DisclosureTableRow(row.item, isExpanded: isOpen) {
                            if isOpen.wrappedValue {
                                ForEach(children) { child in
                                    if let grandchildren = child.children {
                                        let isOpen = Self.expansion(child.item.id, toggled: toggled, isSearching: isSearching)
                                        DisclosureTableRow(child.item, isExpanded: isOpen) {
                                            if isOpen.wrappedValue {
                                                ForEach(grandchildren) { TableRow($0.item) }
                                            }
                                        }
                                    } else {
                                        TableRow(child.item)
                                    }
                                }
                            }
                        }
                    } else {
                        TableRow(row.item)
                    }
                }
            }
        }
    }

    @TableColumnBuilder<TableRowItem, KeyPathComparator<TableRowItem>>
    private var columns: some TableColumnContent<TableRowItem, KeyPathComparator<TableRowItem>> {
        TableColumn("Name", value: \.sortTitle) { row in
            NameCell(row: row).equatable()
        }
        .width(min: 220, ideal: 260)
        .customizationID("name")
        .disabledCustomizationBehavior(.visibility)

        Group {
            metricColumn(.cpu, value: \.cpu)
            metricColumn(.memory, value: \.memory)
            inRAMColumn
            metricColumn(.impact, value: \.impact)
            metricColumn(.energy, value: \.energy)
            metricColumn(.gpu, value: \.gpu)
            metricColumn(.network, value: \.network)
            metricColumn(.disk, value: \.disk)
        }

        TableColumn("Threads", value: \.threads) { row in
            Text(row.threads > 0 ? "\(row.threads)" : "–")
                .font(.metric)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityLabel(row.threads > 0 ? "\(row.threads) threads" : "Not available")
        }
        .width(min: 56, ideal: 64)
        .customizationID("threads")
        .defaultVisibility(.hidden)

        TableColumn("PID") { row in
            Text(row.pid.map(String.init) ?? "")
                .font(.metric)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .width(min: 52, ideal: 60)
        .customizationID("pid")
        .defaultVisibility(.hidden)

        TableColumn("Trend") { row in
            TrendCell(row: row, history: history, column: trendColumn)
        }
        .width(min: 80, ideal: 110)
        .customizationID("trend")
    }

    // Memory matches Activity Monitor, which counts compressed and swapped-out pages; this is what the app actually holds in RAM now.
    private var inRAMColumn: some TableColumnContent<TableRowItem, KeyPathComparator<TableRowItem>> {
        TableColumn("In RAM", value: \.inRAM) { row in
            if row.isUnavailable {
                Text("–")
                    .font(.metric)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.horizontal, 6)
            } else {
                HeatValue(column: .memory, value: row.inRAM)
                    .equatable()
                    .help("How much of this memory is in RAM right now. The rest is compressed or swapped to disk.")
            }
        }
        .width(min: 64, ideal: 76)
        .customizationID("inRAM")
    }

    // SceneStorage only survives with window restoration on, which macOS turns off by default, so column choices live in user defaults.
    private func restoreColumns() {
        guard let saved = try? JSONDecoder().decode(TableColumnCustomization<TableRowItem>.self, from: columnStorage) else { return }
        columnCustomization = saved
    }

    private func quitSelection() {
        guard let id = selection, let row = resolve([id]).first else { return }
        actions.request(.quit, on: row)
    }

    // Groups start closed, or open during a search, and toggled holds the ones changed since.
    // Collapsed groups hand no children to the table, so SwiftUI only diffs the rows people can actually see.
    fileprivate static func expansion(_ id: String, toggled: Binding<Set<String>>, isSearching: Bool) -> Binding<Bool> {
        Binding(
            get: { toggled.wrappedValue.contains(id) != isSearching },
            set: { isOpen in
                if isOpen != isSearching { toggled.wrappedValue.insert(id) } else { toggled.wrappedValue.remove(id) }
            }
        )
    }

    private func metricColumn(_ column: MetricColumn, value: KeyPath<TableRowItem, Double>) -> some TableColumnContent<TableRowItem, KeyPathComparator<TableRowItem>> {
        TableColumn(column.title, value: value) { row in
            if isUnavailable(row, column) {
                Text("–")
                    .font(.metric)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.horizontal, 6)
                    .accessibilityLabel("Not available")
            } else {
                // Memory is tinted in the In RAM column instead: a mostly swapped-out app isn't costing RAM.
                HeatValue(column: column, value: row[keyPath: value], isTinted: column != .memory).equatable()
            }
        }
        .width(min: 64, ideal: column == .network || column == .disk ? 96 : 76)
        .customizationID(column.rawValue)
        .defaultVisibility(column == .disk || column == .gpu || column == .energy ? .hidden : .automatic)
    }

    private func isUnavailable(_ row: TableRowItem, _ column: MetricColumn) -> Bool {
        switch column {
        case .energy: row.lacksPower
        case .disk: row.lacksDisk
        default: row.isUnavailable
        }
    }

    private func resolve(_ ids: Set<TableRowItem.ID>) -> [TableRowItem] {
        var found: [TableRowItem] = []
        func visit(_ items: [TableRowItem]) {
            for item in items {
                if ids.contains(item.id) { found.append(item) }
                if let children = item.children { visit(children) }
            }
        }
        visit(rows)
        return found
    }
}

private struct TreeRow: TableRowContent {
    let item: TableRowItem
    let children: [RowBox]?
    let expanded: Binding<Set<String>>

    @SwiftUI.TableRowBuilder<TableRowItem> var tableRowBody: some TableRowContent<TableRowItem> {
        if let children {
            DisclosureTableRow(item, isExpanded: ProcessTableView.expansion(item.id, toggled: expanded, isSearching: false)) {
                ForEach(children) { TreeRow(item: $0.item, children: $0.children, expanded: expanded) }
            }
        } else {
            TableRow(item)
        }
    }
}

// For as long as a row stays in the table, SwiftUI keeps the list that row first appeared in. Given the rows themselves,
// it held a full old copy of them for every app opened since, so it gets boxes and each update replaces what is in them.
@MainActor
private final class RowBox: Identifiable {
    nonisolated let id: String
    fileprivate(set) var item: TableRowItem
    fileprivate(set) var children: [RowBox]?

    init(id: String, _ item: TableRowItem) {
        self.id = id
        self.item = item
    }
}

@MainActor
private final class RowBoxes {
    private var byID: [String: RowBox] = [:]

    func updated(with rows: [TableRowItem]) -> [RowBox] {
        var current: [String: RowBox] = [:]
        func boxes(_ rows: [TableRowItem]) -> [RowBox] {
            rows.map { item in
                // SwiftUI gives a row its triangle only when the row first appears, so one that gains children has to be a new row.
                // No path can hold a NUL, so the new id is never another project's.
                let id = item.children == nil ? item.id : item.id + "\u{0}"
                let box = byID[id] ?? RowBox(id: id, item)
                box.item = item
                box.children = item.children.map(boxes)
                current[id] = box
                return box
            }
        }
        defer { byID = current }
        return boxes(rows)
    }
}

private struct NameCell: View, Equatable {
    let row: TableRowItem

    nonisolated static func == (lhs: NameCell, rhs: NameCell) -> Bool { lhs.row == rhs.row }

    var body: some View {
        HStack(spacing: Theme.itemSpacing) {
            leading
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(row.title)
                    .lineLimit(1)
                    .layoutPriority(1)
                if let subtitle = row.subtitle {
                    Text(subtitle)
                        .font(.captionText)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            Spacer(minLength: 4)
            ForEach(row.badges.ports, id: \.self) { port in
                Text(":" + String(port))
                    .font(.metricSmall)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Theme.surfaceRaised, in: Capsule())
                    .accessibilityLabel("Port " + String(port))
            }
            if !row.badges.sleepReasons.isEmpty {
                Image(systemName: "moon.zzz.fill")
                    .foregroundStyle(Theme.warning)
                    .help(row.badges.sleepReasons.joined(separator: ", "))
                    .accessibilityLabel("Keeping your Mac awake")
            }
            if row.isSuspended {
                Image(systemName: "pause.circle.fill")
                    .foregroundStyle(Theme.warning)
                    .accessibilityLabel("Paused")
            }
            if row.role != .process && row.count > 1 {
                Text("\(row.count)")
                    .font(.metricSmall)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Theme.surfaceRaised, in: Capsule())
                    .accessibilityLabel("\(row.count) processes")
            }
        }
        .font(.calloutText)
        .help(row.process?.sample.path ?? row.group.bundlePath ?? row.title)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var leading: some View {
        switch row.role {
        case .group:
            GroupIcon(group: row.group, size: 18)
        case .cluster:
            Image(systemName: "square.stack")
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)
        case .process:
            Image(systemName: "circle.fill")
                .font(.system(size: 5))
                .foregroundStyle(.tertiary)
                .frame(width: 18)
                .accessibilityHidden(true)
        }
    }
}

private struct TrendCell: View {
    let row: TableRowItem
    let history: (String) -> GroupHistory
    let column: MetricColumn

    var body: some View {
        if row.role == .group {
            let series = history(row.group.id).series(for: column)
            Sparkline(values: series.values, color: color(series.latest), ceiling: column.trendFloor)
                .frame(height: 20)
                .padding(.vertical, 2)
        }
    }

    private static let heatedTrend = 0.6

    private func color(_ latest: Double) -> Color {
        let heat = column.heat(latest)
        // A column of green squiggles reads as noise; trends stay grey until the app is actually busy.
        return heat > Self.heatedTrend ? Theme.heatColor(heat) : Theme.neutral
    }
}

private struct RowMenu: View {
    let rows: [TableRowItem]
    let actions: ActionController

    @Environment(\.openWindow) private var openWindow

    private static let quitShortcut = KeyboardShortcut(.delete, modifiers: [])

    var body: some View {
        if let row = rows.first {
            let group = row.group
            let part = row.part
            if part == nil || row.role == .process {
                Section(group.name) {
                    groupButton(.quit, title: "Quit \(group.name)", group)
                        .keyboardShortcut(part == nil ? Self.quitShortcut : nil)
                    groupButton(.forceQuit, title: "Force Quit \(group.name)", group)
                    if group.isSuspended {
                        groupButton(.resume, title: "Resume", group)
                    } else {
                        groupButton(.suspend, title: "Pause", group)
                    }
                }
            }
            if let part {
                let noun = part.count == 1 ? "Process" : "Processes"
                Section(part.count == 1 ? "This process (\(part[0].sample.pid))" : "These \(part.count) processes") {
                    partButton(.quit, title: "Quit \(noun)", part, of: row)
                        .keyboardShortcut(Self.quitShortcut)
                    partButton(.forceQuit, title: "Force Quit \(noun)", part, of: row)
                    if row.isSuspended {
                        partButton(.resume, title: "Resume \(noun)", part, of: row)
                    } else {
                        partButton(.suspend, title: "Pause \(noun)", part, of: row)
                    }
                }
            }
            Divider()
            if let target = infoTarget(row) {
                Button("Get Info", systemImage: "info.circle") { openWindow(id: "process-info", value: target.id) }
            }
            Button("Show in Finder", systemImage: "folder") { reveal(row) }
            Button("Copy Details", systemImage: "doc.on.doc") { copy(row) }
            Button("Search the Web for \(row.title)", systemImage: "magnifyingglass") { searchOnline(row.title) }
        }
    }

    private func infoTarget(_ row: TableRowItem) -> ProcessSample? {
        (row.members.first { $0.sample.pid == row.group.mainPid } ?? row.members.first)?.sample
    }

    private func reveal(_ row: TableRowItem) {
        guard row.group.bundlePath == nil, let path = infoTarget(row)?.path, !path.isEmpty else {
            ProcessActions.revealInFinder(row.group)
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    private func groupButton(_ action: ProcessAction, title: String, _ group: AppGroup) -> some View {
        Button(title, systemImage: action.symbol) { actions.request(action, on: group) }
            .disabled(!ProcessActions.canAct(on: group, action: action))
    }

    private func partButton(_ action: ProcessAction, title: String, _ part: [GroupedProcess], of row: TableRowItem) -> some View {
        Button(title) { actions.request(action, on: row) }
            .disabled(part.allSatisfy { ProcessActions.isProtected($0.sample, for: action) })
    }

    private func searchOnline(_ term: String) {
        var components = URLComponents(string: "https://duckduckgo.com/")
        components?.queryItems = [URLQueryItem(name: "q", value: "\(term) macOS process")]
        if let url = components?.url { NSWorkspace.shared.open(url) }
    }

    private func copy(_ row: TableRowItem) {
        let lines = row.members.map { member in
            "\(member.sample.pid)\t\(member.sample.path)\t\(member.sample.arguments.dropFirst().joined(separator: " "))"
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }
}

// Automatic row heights make NSTableView re-measure every visible cell's hosting view after each update, which was half the cost of a refresh.
// Every row is one line, so a fixed height (taken from the environment) is equivalent. SwiftUI offers no switch for it, so the backing table is found and set directly.
private struct FixedRowHeight: NSViewRepresentable {
    let refresh: Int

    private static let minimumColumns = 3

    final class Coordinator {
        weak var table: NSTableView?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        DispatchQueue.main.async { [weak view] in
            if coordinator.table?.window == nil { coordinator.table = view.flatMap(Self.findTable) }
            guard let table = coordinator.table, table.usesAutomaticRowHeights else { return }
            table.usesAutomaticRowHeights = false
        }
    }

    private static func findTable(from view: NSView) -> NSTableView? {
        var ancestor = view.superview
        while let current = ancestor {
            if let table = descendantTable(in: current) { return table }
            ancestor = current.superview
        }
        return nil
    }

    private static func descendantTable(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView, table.tableColumns.count > minimumColumns { return table }
        return view.subviews.lazy.compactMap(descendantTable).first
    }
}
