import Darwin
import Foundation

struct Frame: Sendable {
    let date: Date
    let elapsed: TimeInterval?
    let system: SystemSnapshot
    let groups: [AppGroup]
    let processCount: Int
    var measuresNetwork = false
}

actor SamplingEngine {
    private let processSampler = ProcessSampler()
    private let systemSampler = SystemSampler()
    private let gpuSampler = GPUSampler()
    private let networkSampler = NetworkSampler()
    // One nettop can only tell local traffic apart by listing every connection, at ten times the CPU, so a second one counts it.
    private let localNetworkSampler = NetworkSampler(.local)
    private let sensorSampler = SensorSampler()
    private let batterySampler = BatterySampler()
    private let deviceBatterySampler = DeviceBatterySampler()
    private let powerSampler = PowerSampler()
    private let grouper = AppGrouper()
    private var lastTickUptime: UInt64?
    private var tickCount = 0
    private var awake: [pid_t: [String]] = [:]
    private var isStarted = false
    private var isDetailVisible = false
    private var effort: SamplingEffort = .precise
    // Sleep assertions change rarely and IOPMCopyAssertionsByProcess is the costliest per-tick call, so it refreshes every few ticks.
    private static let assertionRefreshTicks = 5

    func start(effort: SamplingEffort) {
        isStarted = true
        self.effort = effort
        updateNetworkTracking()
    }

    func stop() {
        isStarted = false
        networkSampler.stop()
        localNetworkSampler.stop()
        processSampler.setDetailVisible(false)
    }

    func setDetailVisible(_ isVisible: Bool) {
        isDetailVisible = isVisible
        processSampler.setDetailVisible(isVisible)
        updateNetworkTracking()
    }

    func setEffort(_ effort: SamplingEffort) {
        self.effort = effort
        updateNetworkTracking()
    }

    private func updateNetworkTracking() {
        let isTracking = isStarted && (effort.tracksNetworkWhileHidden || isDetailVisible)
        for sampler in [networkSampler, localNetworkSampler] {
            sampler.setInterval(effort.networkInterval)
            if isTracking { sampler.start() } else { sampler.stop() }
        }
    }

    func tick(regularAppPids: Set<pid_t>) -> Frame {
        var system = systemSampler.sample()
        system.sensors = sensorSampler.sample()
        system.batteryDetails = batterySampler.sample()
        system.battery = system.batteryDetails.map(BatteryInfo.init)
        system.deviceBatteries = deviceBatterySampler.sample()
        let chipPower = powerSampler.isAvailable ? powerSampler.sample() : system.sensors.flatMap(PowerReading.init(smc:))
        system.power = chipPower.map { reading in
            var merged = reading
            merged.systemWatts = system.sensors?.systemWatts
            return merged
        }
        let gpu = gpuSampler.sample()
        let network = networkSampler.rates()
        let localNetwork = localNetworkSampler.rates()
        if tickCount % Self.assertionRefreshTicks == 0 { awake = ProcessResources.sleepAssertions() }
        tickCount += 1
        var samples = processSampler.sample(extras: ProcessExtras(gpu: gpu, network: network, localNetwork: localNetwork, sleepAssertions: awake))
        if !powerSampler.isAvailable, let cpuWatts = system.power?.cpuWatts {
            ProcessEnergy.apportion(cpuWatts: cpuWatts, across: &samples)
        }
        if let gpuWatts = system.power?.gpuWatts {
            ProcessEnergy.chargeGPU(gpuWatts: gpuWatts, across: &samples)
        }
        let groups = grouper.group(samples, regularAppPids: regularAppPids)
        return Frame(
            date: Date(), elapsed: elapsedSinceLastTick(), system: system, groups: groups, processCount: samples.count,
            measuresNetwork: !network.isEmpty && !localNetwork.isEmpty
        )
    }

    // Runs from one set of process readings to the next, the time their rates are averaged over, so rate times elapsed is what
    // was really used even when a tick is slow. Uptime pauses during sleep, as those counters do.
    private func elapsedSinceLastTick() -> TimeInterval? {
        let now = processSampler.readAt
        defer { lastTickUptime = now }
        guard let now, let lastTickUptime, now > lastTickUptime else { return nil }
        return Double(now - lastTickUptime) / 1_000_000_000
    }
}
