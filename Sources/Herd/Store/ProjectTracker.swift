import Foundation

// Idle time is measured from when Herd first saw a process, so a process that was already quiet before Herd launched
// reads as idle for at most as long as Herd has been watching. Sleep, paused updates and the time a process spends paused
// don't count, so its times move forward by as much.
struct ActivityLedger: Sendable {
    struct Entry: Sendable, Equatable {
        let firstSeen: Date
        let lastActive: Date?
        // Also starts again while network use isn't being measured, because the process may be using it.
        let quietSince: Date
    }

    static let cpuThreshold = 0.5
    static let networkThreshold = 1024.0
    // Herd reads at least every 5 seconds, so a longer wait means the Mac slept or updates were paused.
    static let longestStep: TimeInterval = 30

    let date: Date
    let entries: [String: Entry]

    init(date: Date = .distantPast, entries: [String: Entry] = [:]) {
        self.date = date
        self.entries = entries
    }

    func recording(_ samples: [ProcessSample], measuresNetwork: Bool, at date: Date) -> ActivityLedger {
        let step = date.timeIntervalSince(self.date)
        let isGap = step > Self.longestStep
        var next: [String: Entry] = [:]
        next.reserveCapacity(samples.count)
        for sample in samples {
            let skipped = isGap || sample.isSuspended ? step : 0
            let previous = entries[sample.id].map {
                Entry(
                    firstSeen: $0.firstSeen.addingTimeInterval(skipped), lastActive: $0.lastActive?.addingTimeInterval(skipped),
                    quietSince: $0.quietSince.addingTimeInterval(skipped)
                )
            }
            let isActive = Self.isActive(sample)
            next[sample.id] = Entry(
                firstSeen: previous?.firstSeen ?? date, lastActive: isActive ? date : previous?.lastActive,
                quietSince: isActive || !measuresNetwork ? date : previous?.quietSince ?? date
            )
        }
        return ActivityLedger(date: date, entries: next)
    }

    func idle(_ id: String) -> TimeInterval? {
        entries[id].map { max(date.timeIntervalSince($0.lastActive ?? $0.firstSeen), 0) }
    }

    func provenIdle(_ id: String) -> TimeInterval? {
        entries[id].map { max(date.timeIntervalSince($0.quietSince), 0) }
    }

    // One Herd can't read, such as a program root runs, may be busy.
    static func isActive(_ sample: ProcessSample) -> Bool {
        sample.isUnavailable || sample.cpuPercent >= cpuThreshold || sample.netInBps + sample.netOutBps + sample.localNetBps >= networkThreshold
    }
}

@MainActor
final class ProjectTracker {
    private(set) var ledger = ActivityLedger()

    // Every process counts, not only runtimes, because a quiet script can be waiting for a busy helper.
    func record(_ groups: [AppGroup], measuresNetwork: Bool, at date: Date) {
        let samples = groups.flatMap { $0.processes.map(\.sample) }
        ledger = ledger.recording(samples, measuresNetwork: measuresNetwork, at: date)
    }
}
