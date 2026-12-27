import Darwin
import Foundation
import HerdHelperKit

// Per-process values other samplers measure, merged into each sample as it is built so the list isn't copied again.
struct ProcessExtras {
    var gpu: [pid_t: Double] = [:]
    var network: [pid_t: NetworkSampler.Rate] = [:]
    var localNetwork: [pid_t: NetworkSampler.Rate] = [:]
    var sleepAssertions: [pid_t: [String]] = [:]
}

final class ProcessSampler {
    private struct ProcessKey: Hashable {
        let pid: pid_t
        let start: Date
    }

    // A class, so the per-tick cache rebuild moves one reference per process instead of retaining each string and array.
    private final class StaticInfo {
        let id: String
        let path: String
        let name: String
        let arguments: [String]
        let responsiblePid: pid_t
        let comm: String
        let workingDirectory: String?
        let tracksPorts: Bool
        let mayRenameUntil: Date

        init(id: String, path: String, name: String, arguments: [String], responsiblePid: pid_t, comm: String, workingDirectory: String?, tracksPorts: Bool, mayRenameUntil: Date) {
            self.id = id
            self.path = path
            self.name = name
            self.arguments = arguments
            self.responsiblePid = responsiblePid
            self.comm = comm
            self.workingDirectory = workingDirectory
            self.tracksPorts = tracksPorts
            self.mayRenameUntil = mayRenameUntil
        }
    }

    private struct Counters {
        let cpuNanos: UInt64
        let energyNanojoules: UInt64
        let idleWakeups: UInt64
        let diskRead: UInt64
        let diskWrite: UInt64
        let time: UInt64

        static func zero(at time: UInt64) -> Counters {
            Counters(cpuNanos: 0, energyNanojoules: 0, idleWakeups: 0, diskRead: 0, diskWrite: 0, time: time)
        }
    }

    private struct Seen {
        // Nil for a process Herd has never been able to read.
        let counters: Counters?
        let childCpuNanos: UInt64
        let ppid: pid_t
    }

    private struct Tick {
        let uptime: UInt64
        let date: Date
        // When its readings were done, which is later than its start if one of them had to wait.
        let readAt: UInt64
    }

    private struct Reading {
        let counters: Counters?
        // Nil when the root helper took the reading, because it doesn't report this one.
        var childCpuNanos: UInt64?
        let reported: ReportedUsage?
        let memory: UInt64
        let threads: Int
        var compressed: UInt64?
    }

    private let ticksToNanos: Double
    // top walks every thread on the Mac, so it samples slowly and only while someone is looking at per-app numbers.
    private static let topInterval: TimeInterval = 10
    private let top = TopStream(interval: topInterval)
    private let helper = RootHelper.shared
    private var isDetailVisible = false
    private var staticCache: [ProcessKey: StaticInfo] = [:]
    private var previous: [ProcessKey: Seen] = [:]
    private var lastTick: Tick?
    var readAt: UInt64? { lastTick?.readAt }
    private var kinfoBuffer: [kinfo_proc] = []
    private var ports: [ProcessKey: [UInt16]] = [:]
    private var tick = 0
    private static let portRefreshTicks = 5
    private static let renameWindow: TimeInterval = 60
    private static let npmNames: Set<String> = ["npm", "npx", "npm-cli.js", "npx-cli.js"]
    private static let nanosPerSecond = 1_000_000_000.0
    private static let coreCount = Double(ProcessInfo.processInfo.processorCount)
    private static let kernelPid: pid_t = 0
    private static let systemPrefixes = ["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/Library/Apple/", "/usr/bin/", "/bin/"]
    private let currentUid = getuid()
    private let listProcesses: (inout [kinfo_proc]) -> [KernelProcess]
    private let helperUsage: ([pid_t]) -> (usages: [pid_t: RawUsage], readAt: UInt64)?
    private let readUsage: (pid_t, UnsafeMutablePointer<rusage_info_t?>) -> Int32
    private var argumentBuffer = [UInt8](repeating: 0, count: ProcessIntrospection.argumentBufferSize())

    init(
        listProcesses: @escaping (inout [kinfo_proc]) -> [KernelProcess] = { KernelProcessList.all(reusing: &$0) },
        helperUsage: @escaping ([pid_t]) -> (usages: [pid_t: RawUsage], readAt: UInt64)? = RootHelper.shared.usage,
        readUsage: @escaping (pid_t, UnsafeMutablePointer<rusage_info_t?>) -> Int32 = { proc_pid_rusage($0, RUSAGE_INFO_V6, $1) }
    ) {
        self.listProcesses = listProcesses
        self.helperUsage = helperUsage
        self.readUsage = readUsage
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        ticksToNanos = Double(timebase.numer) / Double(timebase.denom)
    }

    deinit {
        pendingTopStop?.cancel()
        top.stop()
    }

    // Restarting top costs about a second of CPU and blanks root processes until its second sample,
    // so a quick Space switch or window cover keeps it running instead of churning.
    private static let topIdleGrace: Duration = .seconds(120)
    private var pendingTopStop: Task<Void, Never>?

    func setDetailVisible(_ isVisible: Bool) {
        isDetailVisible = isVisible
        pendingTopStop?.cancel()
        pendingTopStop = nil
        if isVisible {
            if helper.state != .on { top.start() }
            return
        }
        pendingTopStop = Self.stopAfterGrace(top)
    }

    private static func stopAfterGrace(_ top: TopStream) -> Task<Void, Never> {
        Task.detached {
            try? await Task.sleep(for: topIdleGrace)
            guard !Task.isCancelled else { return }
            top.stop()
        }
    }

    // Any call here can wait: on a busy Mac the process list alone has taken 6 s. So each reading carries its own time, or a
    // long wait's worth of CPU would be divided by one short tick.
    func sample(extras: ProcessExtras = ProcessExtras()) -> [ProcessSample] {
        let uptime = DispatchTime.now().uptimeNanoseconds
        let date = Date()
        var kernelList = listProcesses(&kinfoBuffer)
        var readings = [Reading?](repeating: nil, count: kernelList.count)
        var ended: Set<Int> = []
        // Parents come first, so a process that still answers can't be in its parent's child CPU yet.
        for index in kernelList.indices.sorted(by: { kernelList[$0].startTime < kernelList[$1].startTime }) {
            read(index, of: kernelList, into: &readings, ended: &ended)
        }
        let readAt = DispatchTime.now().uptimeNanoseconds
        for index in ended.sorted(by: >) {
            kernelList.remove(at: index)
            readings.remove(at: index)
        }
        fillUnreadable(readings.indices.filter { readings[$0] == nil }, of: kernelList, into: &readings)
        let samples = buildSamples(kernelList, readings: readings, extras: extras, at: Date())
        lastTick = Tick(uptime: uptime, date: date, readAt: readAt)
        return samples
    }

    // A process can end after the list was taken. Its parent's child CPU has it by then, so it counts as finished in this tick
    // and the parent, which was read before it, is read again.
    private func read(_ index: Int, of kernelList: [KernelProcess], into readings: inout [Reading?], ended: inout Set<Int>) {
        let proc = kernelList[index]
        guard proc.pid != Self.kernelPid else { return }
        readings[index] = readDirect(proc.pid)
        guard readings[index] == nil, errno == ESRCH else { return }
        ended.insert(index)
        guard let parent = kernelList.firstIndex(where: { $0.pid == proc.ppid }), readings[parent] != nil else { return }
        read(parent, of: kernelList, into: &readings, ended: &ended)
        // By now the parent can also have the CPU of another child, one that ended after it was read.
        for sibling in kernelList.indices where kernelList[sibling].ppid == proc.ppid && readings[sibling] != nil {
            guard readDirect(kernelList[sibling].pid) == nil, errno == ESRCH else { continue }
            read(sibling, of: kernelList, into: &readings, ended: &ended)
        }
    }

    // The root helper gives the same exact counters Herd reads for its own processes; top only stands in when the helper can't answer.
    private func fillUnreadable(_ indices: [Int], of kernelList: [KernelProcess], into readings: inout [Reading?]) {
        guard !indices.isEmpty else { return }
        if let helped = helperUsage(indices.map { kernelList[$0].pid }) {
            if top.isActive { top.stop() }
            for index in indices { readings[index] = helped.usages[kernelList[index].pid].map { reading($0, at: helped.readAt) } }
            return
        }
        if isDetailVisible { top.start() }
        let reported = top.usage()
        for index in indices { readings[index] = reported[kernelList[index].pid].map(Self.reading) }
    }

    private static func reading(_ usage: ReportedUsage) -> Reading {
        Reading(counters: nil, reported: usage, memory: usage.footprint, threads: usage.threads)
    }

    private func reading(_ usage: RawUsage, at time: UInt64) -> Reading {
        let counters = Counters(
            cpuNanos: UInt64(Double(usage.cpuTicks) * ticksToNanos),
            energyNanojoules: usage.energyNanojoules,
            idleWakeups: usage.idleWakeups,
            diskRead: usage.diskRead,
            diskWrite: Self.bytesWritten(usage.diskWrite),
            time: time
        )
        return Reading(counters: counters, reported: nil, memory: usage.footprint, threads: Int(usage.threads), compressed: usage.compressed)
    }

    private func buildSamples(_ kernelList: [KernelProcess], readings: [Reading?], extras: ProcessExtras, at date: Date) -> [ProcessSample] {
        let keys = kernelList.map { ProcessKey(pid: $0.pid, start: $0.startTime) }
        let reaped = reapedChildCpu(current: Set(keys))
        var nextPrevious: [ProcessKey: Seen] = [:]
        var nextCache: [ProcessKey: StaticInfo] = [:]
        var nextPorts: [ProcessKey: [UInt16]] = [:]
        nextPrevious.reserveCapacity(kernelList.count)
        nextCache.reserveCapacity(kernelList.count)
        let refreshPorts = tick % Self.portRefreshTicks == 0
        tick += 1
        var samples: [ProcessSample] = []
        samples.reserveCapacity(kernelList.count)
        for (index, proc) in kernelList.enumerated() {
            let key = keys[index]
            let info = staticInfo(proc, cached: staticCache[key], at: date)
            nextCache[key] = info
            let reading = readings[index]
            let seen = previous[key]
            let childCpu = reading?.childCpuNanos ?? Self.mostCpu(since: proc.startTime, at: date)
            nextPrevious[key] = Seen(counters: reading?.counters ?? seen?.counters, childCpuNanos: childCpu, ppid: proc.ppid)
            let countedChildCpu = (seen?.childCpuNanos ?? 0).saturatingAdd(reaped[proc.pid] ?? 0)
            let unseenChildCpu = (reading?.childCpuNanos ?? 0).saturatingSub(countedChildCpu)
            let last = seen?.counters ?? newcomerBaseline(proc)
            var sample = makeSample(proc, info: info, reading: reading, last: last, unseenChildCpu: unseenChildCpu)
            Self.apply(extras, to: &sample)
            if info.tracksPorts {
                let known = refreshPorts ? nil : ports[key]
                nextPorts[key] = known ?? ProcessResources.listeningPorts(proc.pid) ?? []
                sample.listeningPorts = nextPorts[key] ?? []
            }
            samples.append(sample)
        }
        previous = nextPrevious
        staticCache = nextCache
        ports = nextPorts
        return samples
    }

    // A process that started after the previous tick has run only inside this interval, so all of its counters belong
    // to it. Without this baseline every process read 0% on its first tick and short-lived ones were never counted. One that
    // started while that tick was still waiting for its readings has had longer, so its rate runs from its own start.
    private func newcomerBaseline(_ proc: KernelProcess) -> Counters? {
        guard let lastTick, proc.startTime >= lastTick.date else { return nil }
        let started = lastTick.uptime + UInt64(proc.startTime.timeIntervalSince(lastTick.date) * Self.nanosPerSecond)
        return .zero(at: min(started, lastTick.readAt))
    }

    // A parent's child CPU grows when it reaps a child, by all that the child and its own children ever used. What Herd saw of
    // them was counted up to the last tick, so only the rest (children that lived and died between ticks) is added to the
    // parent. A finished parent passes its share up to the nearest process still running.
    private func reapedChildCpu(current: Set<ProcessKey>) -> [pid_t: UInt64] {
        var counted: [pid_t: UInt64] = [:]
        // Children start after their parents, so going youngest first each parent has its children's share before it passes it on.
        for (key, seen) in previous.lazy.filter({ !current.contains($0.key) }).sorted(by: { $0.key.start > $1.key.start }) {
            let own = (seen.counters?.cpuNanos ?? 0).saturatingAdd(seen.childCpuNanos)
            let inherited = counted.removeValue(forKey: key.pid) ?? 0
            counted[seen.ppid] = (counted[seen.ppid] ?? 0).saturatingAdd(own).saturatingAdd(inherited)
        }
        return counted
    }

    // Stands in for child CPU Herd can't read, as with a process root runs: every core since it started. Any less and the rest
    // would be charged to the app above it, all in one tick, when it ends.
    private static func mostCpu(since start: Date, at date: Date) -> UInt64 {
        let seconds = min(max(date.timeIntervalSince(start), 0), ProcessInfo.processInfo.systemUptime)
        return UInt64(seconds * coreCount * nanosPerSecond)
    }

    private static func apply(_ extras: ProcessExtras, to sample: inout ProcessSample) {
        sample.gpuPercent = extras.gpu[sample.pid] ?? 0
        sample.sleepAssertions = extras.sleepAssertions[sample.pid] ?? []
        if let local = extras.localNetwork[sample.pid] { sample.localNetBps = local.inBps + local.outBps }
        guard let rate = extras.network[sample.pid] else { return }
        sample.netInBps = rate.inBps
        sample.netOutBps = rate.outBps
    }

    private func makeSample(_ proc: KernelProcess, info: StaticInfo, reading: Reading?, last: Counters?, unseenChildCpu: UInt64) -> ProcessSample {
        var sample = ProcessSample(
            id: info.id,
            pid: proc.pid,
            ppid: proc.ppid,
            responsiblePid: info.responsiblePid,
            uid: proc.uid,
            name: info.name,
            path: info.path,
            arguments: info.arguments,
            startTime: proc.startTime,
            cpuPercent: 0,
            memoryBytes: reading?.memory ?? 0,
            energyWatts: 0,
            diskReadBps: 0,
            diskWriteBps: 0,
            netInBps: 0,
            netOutBps: 0,
            gpuPercent: 0,
            threads: reading?.threads ?? 0,
            isApproximate: reading == nil,
            isSuspended: proc.isStopped,
            workingDirectory: info.workingDirectory
        )
        sample.isUnavailable = reading == nil
        sample.compressedBytes = min(reading?.compressed ?? 0, sample.memoryBytes)
        if let reported = reading?.reported {
            Self.apply(reported, to: &sample)
            return sample
        }
        guard let current = reading?.counters else { return sample }
        sample.cpuSeconds = Double(current.cpuNanos) / Self.nanosPerSecond
        guard let last, current.time > last.time else { return sample }
        Self.applyRates(from: last, to: current, unseenChildCpu: unseenChildCpu, on: &sample)
        return sample
    }

    private static func apply(_ reported: ReportedUsage, to sample: inout ProcessSample) {
        sample.hasDetailedCounters = false
        sample.cpuPercent = reported.cpuPercent
        sample.energyImpact = reported.energyImpact
        sample.idleWakeups = reported.idleWakeups
        sample.cpuSeconds = reported.cpuSeconds
    }

    private static func applyRates(from last: Counters, to current: Counters, unseenChildCpu: UInt64, on sample: inout ProcessSample) {
        let seconds = Double(current.time - last.time) / nanosPerSecond
        let cpuNanos = current.cpuNanos.saturatingSub(last.cpuNanos) &+ unseenChildCpu
        let wakeups = current.idleWakeups.saturatingSub(last.idleWakeups)
        sample.cpuPercent = Double(cpuNanos) / nanosPerSecond / seconds * 100
        sample.energyWatts = Double(current.energyNanojoules.saturatingSub(last.energyNanojoules)) / nanosPerSecond / seconds
        sample.energyImpact = EnergyImpact.score(cpuNanos: cpuNanos, idleWakeups: wakeups, seconds: seconds)
        sample.idleWakeups = Double(wakeups) / seconds
        sample.diskReadBps = Double(current.diskRead.saturatingSub(last.diskRead)) / seconds
        sample.diskWriteBps = Double(current.diskWrite.saturatingSub(last.diskWrite)) / seconds
    }

    private func readDirect(_ pid: pid_t) -> Reading? {
        var usage = rusage_info_v6()
        let status = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                readUsage(pid, $0)
            }
        }
        guard status == 0 else { return nil }
        let readAt = DispatchTime.now().uptimeNanoseconds
        let ticks = usage.ri_user_time &+ usage.ri_system_time
        let childTicks = usage.ri_child_user_time &+ usage.ri_child_system_time
        let counters = Counters(
            cpuNanos: UInt64(Double(ticks) * ticksToNanos),
            energyNanojoules: usage.ri_energy_nj,
            idleWakeups: usage.ri_pkg_idle_wkups,
            diskRead: usage.ri_diskio_bytesread,
            diskWrite: Self.bytesWritten(usage.ri_diskio_byteswritten),
            time: readAt
        )
        return Reading(
            counters: counters, childCpuNanos: UInt64(Double(childTicks) * ticksToNanos), reported: nil,
            memory: usage.ri_phys_footprint, threads: threadCount(pid),
            compressed: CompressedMemory.bytes(of: pid, footprint: usage.ri_phys_footprint)
        )
    }

    // The kernel reports all I/O minus reads and counts the two separately, so a reading taken in between comes out below zero.
    static func bytesWritten(_ reported: UInt64) -> UInt64 {
        UInt64(max(Int64(bitPattern: reported), 0))
    }

    private func threadCount(_ pid: pid_t) -> Int {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else { return 0 }
        return Int(info.pti_threadnum)
    }

    // Node tools, npm above all, rename themselves while starting up, which changes neither their pid nor their comm.
    private func staticInfo(_ proc: KernelProcess, cached: StaticInfo?, at date: Date) -> StaticInfo {
        guard let cached, cached.comm == proc.comm else { return loadStaticInfo(proc) }
        guard date < cached.mayRenameUntil else { return cached }
        let fresh = loadStaticInfo(proc)
        return fresh.arguments.isEmpty ? cached : fresh
    }

    // npm keeps its own name until it has fetched the package it was asked to run, however long that takes.
    private static func mayRenameUntil(_ arguments: [String], startTime: Date) -> Date {
        let isStartingNpm = arguments.contains { npmNames.contains(($0 as NSString).lastPathComponent) }
        return isStartingNpm ? .distantFuture : startTime.addingTimeInterval(renameWindow)
    }

    private func loadStaticInfo(_ proc: KernelProcess) -> StaticInfo {
        let path = ProcessIntrospection.executablePath(proc.pid)
        let arguments = ProcessIntrospection.arguments(proc.pid, buffer: &argumentBuffer)
        let name = path.isEmpty ? (proc.pid == 0 ? "kernel_task" : proc.comm) : (path as NSString).lastPathComponent
        let isRuntime = Runtime.detect(executableName: name) != nil
        let isUserTool = proc.uid == currentUid && !path.isEmpty && !path.contains(".app/") && !Self.systemPrefixes.contains { path.hasPrefix($0) }
        return StaticInfo(
            id: "\(proc.pid)@\(Int64(proc.startTime.timeIntervalSince1970 * 1_000_000))",
            path: path,
            name: name,
            arguments: arguments,
            responsiblePid: ProcessIntrospection.responsiblePid(proc.pid),
            comm: proc.comm,
            workingDirectory: isRuntime ? ProcessResources.workingDirectory(proc.pid) : nil,
            tracksPorts: isRuntime || isUserTool,
            mayRenameUntil: isRuntime ? Self.mayRenameUntil(arguments, startTime: proc.startTime) : .distantPast
        )
    }
}

private extension UInt64 {
    func saturatingSub(_ other: UInt64) -> UInt64 { self > other ? self - other : 0 }
    func saturatingAdd(_ other: UInt64) -> UInt64 { self > .max - other ? .max : self + other }
}
