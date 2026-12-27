import Foundation
import SwiftUI
import Testing
@testable import Herd

@Suite struct PowerModeTests {
    @Test func automaticFollowsThePowerSource() {
        #expect(PowerMode.automatic.effort(onBattery: false, lowPowerMode: false) == .precise)
        #expect(PowerMode.automatic.effort(onBattery: true, lowPowerMode: false) == .efficient)
        #expect(PowerMode.automatic.effort(onBattery: false, lowPowerMode: true) == .efficient)
    }

    @Test func fixedModesIgnoreThePowerSource() {
        #expect(PowerMode.precise.effort(onBattery: true, lowPowerMode: true) == .precise)
        #expect(PowerMode.efficient.effort(onBattery: false, lowPowerMode: false) == .efficient)
    }

    @Test func efficientSamplesLessAndDropsHiddenNetworkTracking() {
        #expect(SamplingEffort.efficient.interval.rawValue > SamplingEffort.precise.interval.rawValue)
        #expect(SamplingEffort.precise.tracksNetworkWhileHidden)
        #expect(!SamplingEffort.efficient.tracksNetworkWhileHidden)
    }
}

// Full counts app traffic all the time. Automatic is Light on battery, and the totals cover the whole day.
@MainActor @Suite struct LightModeNoteTests {
    private static let note = "When Herd's Mode is Light, app traffic is counted only while a Herd window is showing"

    @Test(arguments: zip(PowerMode.allCases, [true, false, true])) func appearsOnlyWhereLightCanApply(mode: PowerMode, isShown: Bool) throws {
        let suite = FileManager.default.temporaryDirectory.path + "/herd-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MonitorStore.fixture()
        store.use(mode)
        for _ in 0..<2 { store.show([.fixture("bundle:editor", bundle: "/Applications/Editor.app", [(.fixture(pid: 7, cpu: 50), "Editor")])]) }
        let network = PerformanceView(section: .network).environment(store).defaultAppStorage(defaults).frame(width: 900, height: 900)
        let apps = AppHistoryView().environment(store).frame(width: 900, height: 400)
        #expect(OffscreenWindow(network).spokenText.contains(Self.note) == isShown)
        #expect(OffscreenWindow(apps).spokenText.contains(Self.note) == isShown)
    }
}
