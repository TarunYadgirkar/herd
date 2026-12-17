import Foundation
import HerdMCPKit

// herdapp:// links open a page of Herd from anywhere: Shortcuts, Raycast, Alfred, a terminal (`open herdapp://projects`)
// or a note. The scheme isn't "herd" because Laravel Herd already answers to that.
//
//   herdapp://processes            herdapp://projects          herdapp://history
//   herdapp://performance/cpu      (memory, gpu, network, disk, energy, sensors, battery)
//   herdapp://app/Google%20Chrome  selects that app in the process list
enum HerdLink: Equatable {
    static let scheme = "herdapp"

    case page(SidebarItem)
    case app(String)

    init?(_ url: URL) {
        guard url.scheme?.lowercased() == Self.scheme, let host = url.host(percentEncoded: false)?.lowercased() else { return nil }
        let rest = url.pathComponents.filter { $0 != "/" }
        switch host {
        case "processes", "projects", "history":
            guard let item = SidebarItem(rawValue: host) else { return nil }
            self = .page(item)
        case "performance":
            guard let section = PerformanceSection(rawValue: rest.first?.lowercased() ?? PerformanceSection.cpu.rawValue) else { return nil }
            self = .page(.performance(section))
        case "app":
            let name = rest.joined(separator: "/")
            guard !name.isEmpty else { return nil }
            self = .app(name)
        default:
            return nil
        }
    }

    // The sidebar page to show and, for an app link, which app to select.
    @MainActor
    func open(in store: MonitorStore) {
        switch self {
        case .page(let item):
            UserDefaults.standard.set(item.rawValue, forKey: "sidebarItem")
        case .app(let name):
            UserDefaults.standard.set(SidebarItem.processes.rawValue, forKey: "sidebarItem")
            // A link that launched Herd arrives before the first sample, so the app is looked up once there is one.
            Task { await Self.select(name, in: store) }
        }
        MainWindowOpener.open()
    }

    private static let firstFramePolls = 20
    private static let firstFramePoll = Duration.milliseconds(250)

    @MainActor
    private static func select(_ name: String, in store: MonitorStore) async {
        for _ in 0..<firstFramePolls {
            if let snapshot = store.mcpSnapshot {
                if let group = try? MCPReadTools.resolveApp(["app": .string(name)], in: snapshot.groups) { store.requestedSelection = group.id }
                return
            }
            try? await Task.sleep(for: firstFramePoll)
        }
    }
}
