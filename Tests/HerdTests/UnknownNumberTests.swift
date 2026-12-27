import SwiftUI
import Testing
@testable import Herd

// Without the root helper, macOS gives Herd no power or disk figures for system processes. The samples then hold zeros that mean "unknown".
@MainActor
@Suite(.serialized) struct UnknownNumberTests {
    private let store = MonitorStore.fixture()

    private func sample(pid: pid_t = 900, hasCounters: Bool = false) -> ProcessSample {
        var sample = ProcessSample.fixture(pid: pid, name: "WindowServer", cpu: 12)
        sample.hasDetailedCounters = hasCounters
        return sample
    }

    private func unreadable(pid: pid_t = 900) -> ProcessSample {
        var sample = ProcessSample.fixture(pid: pid, name: "WindowServer")
        sample.isApproximate = true
        sample.isUnavailable = true
        return sample
    }

    private func spoken(_ view: some View, showing samples: [ProcessSample]) -> [String] {
        store.show([.fixture("WindowServer", main: 900, samples.map { ($0, $0.name) })])
        return OffscreenWindow(view.environment(store).environment(ActionController(store: store))).spokenText
    }

    private func panel(_ samples: [ProcessSample]) -> [String] {
        spoken(InspectorView(groupID: "WindowServer", processID: nil).frame(width: 340, height: 900), showing: samples)
    }

    @Test func theDetailsPanelSaysPowerAndDiskAreUnknown() {
        let text = panel([sample()])
        #expect(text.contains("CPU, 12%"))
        #expect(text.contains("Power, Not available"))
        #expect(text.contains("Disk, Not available"))
    }

    @Test func theDetailsPanelShowsFiguresOnceAnyProcessHasThem() {
        let text = panel([sample(), sample(pid: 901, hasCounters: true)])
        #expect(text.contains("Power, 0.00 W"))
        #expect(text.contains("Disk, 0 KB/s"))
    }

    @Test func theDetailsPanelShowsNoNumbersForAProcessItCannotRead() {
        let text = panel([unreadable()])
        #expect(text.contains("CPU, Not available"))
        #expect(!text.contains { $0.contains("in RAM") })
    }

    @Test func theInfoWindowSaysPowerIsUnknown() {
        let service = sample()
        let text = spoken(ProcessInfoView(processID: service.id).frame(width: 480, height: 700), showing: [service])
        #expect(text.contains("CPU, 12% = 12%"))
        #expect(text.contains("Power, – = Not available"))
    }

    @Test func theMenuBarListSaysPowerIsUnknown() throws {
        let suite = "herd-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(MetricColumn.energy.rawValue, forKey: "menuBarMetric")
        let text = spoken(MenuBarView().defaultAppStorage(defaults), showing: [sample()])
        #expect(!text.contains { $0.contains("0.00 W") })
        #expect(text.contains("WindowServer, 1 process, Not available"))
    }

    @Test func aStackInTheTableSaysWhatItsProcessesDo() throws {
        func stack(_ samples: [ProcessSample]) throws -> TableRowItem {
            let group = AppGroup.fixture("shop", project: "/Users/x/shop", samples.map { ($0, "worker") } + [(sample(pid: 950, hasCounters: true), "server")])
            return try #require(TableRowBuilder.rows(for: [group], query: "").first?.children?.first { $0.role == .cluster })
        }
        #expect(try stack([sample(), sample(pid: 901)]).lacksCounters)
        #expect(try stack([unreadable(), unreadable(pid: 901)]).isUnavailable)
        #expect(try !stack([sample(), sample(pid: 901, hasCounters: true)]).lacksCounters)
    }
}
