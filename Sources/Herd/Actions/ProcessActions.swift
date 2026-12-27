import AppKit
import Darwin

enum ProcessAction: String, Identifiable {
    case quit, forceQuit, suspend, resume

    var id: String { rawValue }

    var title: String {
        switch self {
        case .quit: "Quit"
        case .forceQuit: "Force Quit"
        case .suspend: "Pause"
        case .resume: "Resume"
        }
    }

    func doneMessage(_ name: String) -> String {
        switch self {
        case .quit: "Asked \(name) to quit"
        case .forceQuit: "Force quit \(name)"
        case .suspend: "Paused \(name)"
        case .resume: "Resumed \(name)"
        }
    }

    var symbol: String {
        switch self {
        case .quit: "xmark.circle"
        case .forceQuit: "xmark.octagon"
        case .suspend: "pause.circle"
        case .resume: "play.circle"
        }
    }

    var isDestructive: Bool { self == .forceQuit }

    var signal: Int32 {
        switch self {
        case .quit: SIGTERM
        case .forceQuit: SIGKILL
        case .suspend: SIGSTOP
        case .resume: SIGCONT
        }
    }
}

struct ActionOutcome {
    let succeeded: Int
    let protectedNames: [String]
    let deniedNames: [String]
    let goneNames: [String]

    func message(for action: ProcessAction, name: String) -> String {
        if succeeded > 0 && !deniedNames.isEmpty {
            return "\(action.doneMessage(name)). macOS kept \(list(deniedNames)) running because it belongs to the system."
        }
        if succeeded > 0 { return action.doneMessage(name) }
        if !deniedNames.isEmpty {
            return "macOS didn't let Herd \(action.title.lowercased()) \(list(deniedNames)). Only an administrator can stop system processes."
        }
        if !protectedNames.isEmpty { return "\(list(protectedNames)) keeps macOS running, so Herd won't touch it." }
        if !goneNames.isEmpty { return "\(name) had already exited." }
        return "Nothing to \(action.title.lowercased()) in \(name)."
    }

    private func list(_ names: [String]) -> String {
        names.prefix(3).joined(separator: ", ")
    }
}

enum ProcessActions {
    // Signalling these logs you out, hangs the Mac, or kills Herd itself.
    private static let protectedNames: Set<String> = ["WindowServer", "loginwindow", "launchd", "kernel_task"]
    // Pausing these freezes the desktop or every app that talks to them, with no way back to Herd to resume them.
    private static let unpausableNames: Set<String> = [
        "Dock", "Finder", "SystemUIServer", "ControlCenter", "NotificationCenter", "WindowManager", "coreaudiod", "hidd",
        "cfprefsd", "lsd", "distnoted", "pboard", "TextInputMenuAgent", "universalaccessd",
    ]
    private static let systemPrefixes = ["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/Library/Apple/"]
    private static let currentUid = getuid()
    private static let startTolerance: TimeInterval = 1

    // A sample can be minutes old while updates are paused, and macOS hands a finished process's pid to a new one.
    // Signalling by pid alone could then hit a stranger, so the process must still have the start time Herd saw.
    static func isStillRunning(_ sample: ProcessSample, kernel: KernelProcess?) -> Bool {
        guard let kernel, kernel.pid == sample.pid, !kernel.isZombie else { return false }
        guard let start = sample.startTime else { return true }
        return abs(kernel.startTime.timeIntervalSince(start)) < startTolerance
    }

    private static func isStillRunning(_ sample: ProcessSample) -> Bool {
        isStillRunning(sample, kernel: KernelProcessList.process(sample.pid))
    }

    static func isProtected(_ sample: ProcessSample, for action: ProcessAction = .quit) -> Bool {
        if sample.pid <= 1 || sample.pid == getpid() || protectedNames.contains(sample.name) { return true }
        guard action == .suspend else { return false }
        return unpausableNames.contains(sample.name) || sample.uid != currentUid || systemPrefixes.contains { sample.path.hasPrefix($0) }
    }

    static func canAct(on group: AppGroup, action: ProcessAction = .quit) -> Bool {
        if action == .suspend && group.kind == .system { return false }
        if action != .resume && !group.isSafeQuitTarget { return false }
        return group.processes.contains { !isProtected($0.sample, for: action) }
    }

    @MainActor
    static func perform(_ action: ProcessAction, on group: AppGroup) -> ActionOutcome {
        if action == .quit, let app = runningApp(for: group) {
            // A stopped app can't handle the Quit Apple Event. It may have been stopped since the last reading, so macOS is asked.
            // Another copy of the app, with what it started, stays paused.
            let copies = group.processes.map(\.sample).filter { $0.path == group.executablePath }.map(\.pid)
            for sample in group.processes.map(\.sample) where KernelProcessList.process(sample.pid)?.isStopped == true && isStillRunning(sample) {
                let owners = MCPActionTools.ancestors(of: sample.pid).intersection(copies)
                guard owners.isEmpty || owners.contains(app.processIdentifier) else { continue }
                kill(sample.pid, SIGCONT)
                PauseLedger.forget(sample)
            }
            if app.terminate() { return ActionOutcome(succeeded: 1, protectedNames: [], deniedNames: [], goneNames: []) }
        }
        if action == .forceQuit, let app = runningApp(for: group) {
            app.forceTerminate()
        }
        return send(action, to: group.processes.map(\.sample))
    }

    static func perform(_ action: ProcessAction, on sample: ProcessSample) -> ActionOutcome {
        send(action, to: [sample])
    }

    static func perform(_ action: ProcessAction, on samples: [ProcessSample]) -> ActionOutcome {
        send(action, to: samples)
    }

    private static func send(_ action: ProcessAction, to samples: [ProcessSample]) -> ActionOutcome {
        var succeeded = 0
        var protected: Set<String> = []
        var denied: Set<String> = []
        var gone: Set<String> = []
        for sample in samples {
            if isProtected(sample, for: action) {
                protected.insert(sample.name)
            } else if !isStillRunning(sample) {
                gone.insert(sample.name)
            } else if kill(sample.pid, action.signal) == 0 {
                succeeded += 1
                // A stopped process keeps SIGTERM pending until it's continued.
                if action == .quit { kill(sample.pid, SIGCONT) }
                action == .suspend ? PauseLedger.record(sample) : PauseLedger.forget(sample)
            } else if errno == EPERM {
                denied.insert(sample.name)
            } else {
                gone.insert(sample.name)
            }
        }
        return ActionOutcome(succeeded: succeeded, protectedNames: protected.sorted(), deniedNames: denied.sorted(), goneNames: gone.sorted())
    }

    private static func runningApp(_ sample: ProcessSample) -> NSRunningApplication? {
        guard isStillRunning(sample), let app = NSRunningApplication(processIdentifier: sample.pid), app.activationPolicy != .prohibited else { return nil }
        return app
    }

    @MainActor
    private static func runningApp(for group: AppGroup) -> NSRunningApplication? {
        group.processes.first { $0.sample.pid == group.mainPid }.flatMap { runningApp($0.sample) }
    }

    // A helper app inside the bundle has a Quit command of its own, which doesn't quit the app.
    static func isRunningApp(_ sample: ProcessSample, bundlePath: String?) -> Bool {
        guard let bundlePath, sample.path.hasPrefix("\(bundlePath)/Contents/MacOS/") else { return false }
        return runningApp(sample) != nil
    }

    @MainActor
    static func hasRunningApp(_ group: AppGroup) -> Bool {
        runningApp(for: group) != nil
    }

    @MainActor
    static func revealInFinder(_ group: AppGroup) {
        guard let path = group.bundlePath ?? group.executablePath, !path.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}
