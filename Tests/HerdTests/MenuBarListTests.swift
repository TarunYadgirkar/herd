import AppKit
import SwiftUI
import Testing
@testable import Herd

// Hosts a view in a window that is never put on screen and hands it pointer events directly.
@MainActor
private final class OffscreenPointer {
    private let window: NSWindow
    private let host: NSView

    init(_ view: some View) {
        _ = NSApplication.shared
        host = NSHostingView(rootView: view.frame(maxHeight: .infinity, alignment: .top))
        host.frame.size = host.fittingSize
        window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        settle()
    }

    func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        host.layoutSubtreeIfNeeded()
    }

    func move(to point: CGPoint) throws {
        let event = try #require(NSEvent.mouseEvent(
            with: .mouseMoved, location: host.convert(point, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0
        ))
        host.mouseMoved(with: event)
        host.mouseEntered(with: event)
        settle()
    }

    // False when there is nothing to click there.
    @discardableResult
    func click(at point: CGPoint) -> Bool {
        guard let control = host.hitTest(host.convert(point, to: host.superview)) as? NSControl else { return false }
        control.performClick(nil)
        settle()
        return true
    }
}

@MainActor
@Suite(.serialized) struct MenuBarListTests {
    private let store = MonitorStore.fixture()
    private let apps: [Sleeper]
    private let groups: [AppGroup]
    private let pointer: OffscreenPointer

    // The quit buttons sit at the right edge of each row, and the rows are 27 points apart.
    private static func quitButton(_ row: Int) -> CGPoint { CGPoint(x: 320, y: 127 + 27 * Double(row)) }

    init() throws {
        apps = try (0..<4).map { _ in try Sleeper() }
        groups = try apps.enumerated().map { index, app in
            let sample = try app.sample(name: "app\(index)", cpu: Double(90 - index * 20))
            return AppGroup.fixture(sample.name, main: sample.pid, [(sample, sample.name)])
        }
        store.show(groups)
        pointer = OffscreenPointer(MenuBarView().environment(store).environment(ActionController(store: store)))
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
