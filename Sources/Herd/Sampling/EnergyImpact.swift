import Foundation

// The score top(1) prints as POWER and Activity Monitor shows as Energy Impact: CPU time plus 500 µs per package idle wakeup.
// pmenergy's QoS and disk weights are left out because top and Activity Monitor don't apply them.
enum EnergyImpact {
    private static let idleWakeupCostMicros = 500.0
    private static let nanosPerMicro = 1_000.0
    private static let microsPerSecond = 1_000_000.0
    private static let percent = 100.0

    static func score(cpuNanos: UInt64, idleWakeups: UInt64, seconds: Double) -> Double {
        guard seconds > 0 else { return 0 }
        let chargedMicros = Double(cpuNanos) / nanosPerMicro + Double(idleWakeups) * idleWakeupCostMicros
        return chargedMicros / (seconds * microsPerSecond) * percent
    }
}

// Intel Macs leave ri_energy_nj at zero, so each process is charged the CPU package power in proportion to its CPU time.
enum ProcessEnergy {
    static func apportion(cpuWatts: Double, across samples: inout [ProcessSample]) {
        guard cpuWatts > 0, !samples.contains(where: { $0.energyWatts > 0 }) else { return }
        let totalCPU = samples.reduce(0) { $0 + max($1.cpuPercent, 0) }
        guard totalCPU > 0 else { return }
        for index in samples.indices {
            samples[index].energyWatts = cpuWatts * max(samples[index].cpuPercent, 0) / totalCPU
            samples[index].isPowerEstimated = true
        }
    }

    // No per-process GPU energy counter exists, so each process is charged the GPU's power in proportion to its GPU time.
    static func chargeGPU(gpuWatts: Double, across samples: inout [ProcessSample]) {
        guard gpuWatts > 0 else { return }
        let totalGPU = samples.reduce(0) { $0 + max($1.gpuPercent, 0) }
        guard totalGPU > 0 else { return }
        for index in samples.indices {
            samples[index].energyWatts += gpuWatts * max(samples[index].gpuPercent, 0) / totalGPU
        }
    }
}
