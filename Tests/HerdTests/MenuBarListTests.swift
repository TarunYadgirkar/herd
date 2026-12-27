import AppKit
import SwiftUI
import Testing
@testable import Herd

@MainActor
@Suite(.serialized) struct MenuBarListTests {
    private let store = MonitorStore.fixture()
    private let apps: [Sleeper]
    private let groups: [AppGroup]
    private let pointer: OffscreenWindow

    // The quit buttons sit at the right edge of each row, and the rows are 27 points apart.
    private static func quitButton(_ row: Int) -> CGPoint { CGPoint(x: 320, y: 127 + 27 * Double(row)) }

    init() throws {
        apps = try (0..<4).map { _ in try Sleeper() }
        groups = try apps.enumerated().map { index, app in
            let sample = try app.sample(name: "app\(index)", cpu: Double(90 - index * 20))
            return AppGroup.fixture(sample.name, main: sample.pid, [(sample, sample.name)])
        }
        store.show(groups)
        pointer = OffscreenWindow(MenuBarView().environment(store).environment(ActionController(store: store)))
    }

    private func clickQuit(_ row: Int) throws -> Bool {
        try pointer.move(to: Self.quitButton(row))
        return pointer.click(at: Self.quitButton(row))
    }

    private func closeTopApp() {
        store.show(Array(groups.dropFirst()))
        pointer.settle()
    }

    @Test func aSecondClickAfterAnAppClosesDoesNotQuitTheNextOne() throws {
        let firstClickLanded = try clickQuit(0)
        #expect(firstClickLanded)
        #expect(apps[0].exits(within: 2))

        closeTopApp()
        let secondClickLanded = try clickQuit(0)
        #expect(!secondClickLanded)
        #expect(!apps[1].exits(within: 0.3))
    }

    @Test func theOtherRowsStayWhereTheyWere() throws {
        try pointer.move(to: Self.quitButton(2))
        closeTopApp()
        let landed = try clickQuit(2)
        #expect(landed)
        #expect(apps[2].exits(within: 2))
    }

    @Test func theGapClosesOnceThePointerLeaves() throws {
        try pointer.move(to: Self.quitButton(0))
        closeTopApp()
        try pointer.move(to: CGPoint(x: 100, y: 20))
        let landed = try clickQuit(0)
        #expect(landed)
        #expect(apps[1].exits(within: 2))
    }
}
