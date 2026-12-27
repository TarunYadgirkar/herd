import AppKit
import SwiftUI
import Testing
@testable import Herd

// Hosts a view in a window that is never put on screen so a test can point at it, click it and read it.
@MainActor
final class OffscreenWindow {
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
        Self.waitUntilDrawn()
        host.layoutSubtreeIfNeeded()
    }

    // SwiftUI redraws from the main run loop, so it is done once nothing has come up there for a moment.
    static func waitUntilDrawn() {
        let deadline = Date().addingTimeInterval(0.2)
        while CFRunLoopRunInMode(.defaultMode, 0.02, true) == .handledSource, Date() < deadline {}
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

    // What a screen reader would say, one entry per element.
    var spokenText: [String] {
        // SwiftUI builds this tree only once something asks for it.
        NSApplication.shared.setValue(true, forKey: "accessibilityEnhancedUserInterface")
        settle()
        // SwiftUI's elements answer the accessibility calls without declaring the protocol, so they are asked as plain objects.
        func collect(_ element: AnyObject) -> [String] {
            // A chart is a group to SwiftUI, and says its value only in the description.
            let values = ["accessibilityValue", "accessibilityValueDescription"].map { key in
                element.responds(to: NSSelectorFromString(key)) ? (element as? NSObject)?.value(forKey: key).map { "\($0)" } : nil
            }
            let texts = [element.accessibilityLabel?() ?? nil] + values
            let own = texts.compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " = ")
            let children = (element as? NSTableView).map(cells) ?? (element.accessibilityChildren?() ?? nil) ?? []
            return (own.isEmpty ? [] : [own]) + children.flatMap { collect($0 as AnyObject) }
        }
        return collect(host)
    }

    // A table lists its rows to a screen reader without what is in them, so its cells are asked instead.
    private func cells(of table: NSTableView) -> [NSView] {
        var cells: [NSView] = []
        table.enumerateAvailableRowViews { row, _ in cells += row.subviews.flatMap(\.subviews) }
        return cells
    }
}
