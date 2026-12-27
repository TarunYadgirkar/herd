import AppKit
import SwiftUI

struct WindowVisibilityReader: NSViewRepresentable {
    let onChange: (Bool) -> Void
    var onClose: () -> Void = {}

    func makeNSView(context: Context) -> VisibilityView {
        let view = VisibilityView()
        view.onChange = onChange
        view.onClose = onClose
        return view
    }

    func updateNSView(_ nsView: VisibilityView, context: Context) {
        nsView.onChange = onChange
        nsView.onClose = onClose
    }

    final class VisibilityView: NSView {
        var onChange: ((Bool) -> Void)?
        var onClose: (() -> Void)?
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else {
                reportCurrentState()
                return
            }
            let names: [Notification.Name] = [NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification]
            observers = names.map { name in
                let isClosing = name == NSWindow.willCloseNotification
                return NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self, weak window] _ in
                    MainActor.assumeIsolated {
                        // Observers stay after a close: SwiftUI can reshow the same window, and only a later
                        // occlusion change reports it visible again. viewDidMoveToWindow removes them on teardown.
                        self?.onChange?(!isClosing && (window?.occlusionState.contains(.visible) ?? false))
                        if isClosing {
                            self?.onClose?()
                            self?.reportIfShownAgain()
                        }
                    }
                }
            }
            reportCurrentState()
        }

        // A herdapp:// link closes the open window and shows it again at once, too fast for macOS to report a change.
        private func reportIfShownAgain() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let window, window.isVisible, window.occlusionState.contains(.visible) else { return }
                onChange?(true)
            }
        }

        // The state is read when the deferred call runs, not when it's queued: an occlusion notification can be delivered
        // in between, and a value captured earlier would overwrite it with a stale "not visible" and leave the window blank.
        private func reportCurrentState() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onChange?(self.window?.occlusionState.contains(.visible) ?? false)
            }
        }
    }
}
