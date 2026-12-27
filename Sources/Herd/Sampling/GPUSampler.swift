import Darwin
import Foundation
import IOKit

final class GPUSampler {
    private static let acceleratorClass = "IOAccelerator"
    private static let creatorKey = "IOUserClientCreator"
    private static let usageKey = "AppUsage"
    private static let gpuTimeKey = "accumulatedGPUTime"
    private static let pidPrefix = "pid "
    private static let fullScale = 100.0

    // The registry can take seconds to answer on a busy Mac, so each process's total carries the time it was read.
    struct Total {
        var nanos: UInt64
        var readAt: UInt64
    }

    private var previousTotals: [pid_t: Total] = [:]
    private var previousTime: UInt64?

    init() {}

    func sample() -> [pid_t: Double] {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        return rates(Self.readTotals(), startedAt: now)
    }

    func rates(_ totals: [pid_t: Total], startedAt now: UInt64) -> [pid_t: Double] {
        defer {
            previousTotals = totals
            previousTime = now
        }
        guard let previousTime else { return [:] }
        var result: [pid_t: Double] = [:]
        result.reserveCapacity(totals.count)
        for (pid, total) in totals {
            let previous = previousTotals[pid] ?? Total(nanos: 0, readAt: previousTime)
            guard total.nanos > previous.nanos, total.readAt > previous.readAt else { continue }
            result[pid] = Double(total.nanos - previous.nanos) / Double(total.readAt - previous.readAt) * Self.fullScale
        }
        return result
    }

    private static func readTotals() -> [pid_t: Total] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(acceleratorClass), &iterator) == KERN_SUCCESS else {
            return [:]
        }
        defer { IOObjectRelease(iterator) }

        var totals: [pid_t: Total] = [:]
        forEach(in: iterator) { accelerator in
            accumulateClients(of: accelerator, into: &totals)
        }
        return totals
    }

    private static func accumulateClients(of accelerator: io_object_t, into totals: inout [pid_t: Total]) {
        var children: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &children) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(children) }

        forEach(in: children) { client in
            guard let pid = creatorPid(of: client) else { return }
            let nanos = (totals[pid]?.nanos ?? 0) + gpuTime(of: client)
            totals[pid] = Total(nanos: nanos, readAt: clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
        }
    }

    private static func forEach(in iterator: io_iterator_t, _ body: (io_object_t) -> Void) {
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            body(entry)
            IOObjectRelease(entry)
        }
    }

    private static func property(_ key: String, of entry: io_object_t) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static func creatorPid(of client: io_object_t) -> pid_t? {
        guard let creator = property(creatorKey, of: client) as? String, creator.hasPrefix(pidPrefix) else { return nil }
        let digits = creator.dropFirst(pidPrefix.count).prefix { $0.isNumber }
        return pid_t(digits)
    }

    private static func gpuTime(of client: io_object_t) -> UInt64 {
        guard let usage = property(usageKey, of: client) as? [[String: Any]] else { return 0 }
        return usage.reduce(0) { sum, entry in
            sum + ((entry[gpuTimeKey] as? NSNumber)?.uint64Value ?? 0)
        }
    }
}
