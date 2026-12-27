import SwiftUI

struct CPUPerformanceView: View {
    let context: PerformanceContext
    let cores: [CorePoint]

    private var system: SystemSnapshot { context.system }

    var body: some View {
        PerformanceHeader(
            title: "CPU",
            value: Format.percent(system.cpuTotal * 100),
            stats: stats
        )
        PerformanceChart(
            title: "CPU usage",
            series: ChartSeries.stacked([
                ChartLayer(name: "Programs", color: ChartPalette.cpuUser, values: context.points.map(\.cpuUser), recordedPeak: context.peak(\.cpuUser)),
                ChartLayer(name: "Kernel", color: ChartPalette.cpuSystem, values: context.points.map(\.cpuSystem), recordedPeak: context.peak(\.cpuSystem)),
            ]),
            unit: .fraction,
            context: context,
            yDomain: 0...1,
            contributors: .cpu
        )
        CoreGrid(
            usage: system.perCoreUsage,
            history: cores,
            range: context.historyRange,
            readings: system.power?.clusters,
            temperatures: system.sensors?.temperatures ?? []
        )
    }

    private var stats: [PerformanceStat] {
        [
            PerformanceStat(label: "Programs", value: Format.percent(system.cpuUser * 100), swatch: ChartPalette.cpuUser),
            PerformanceStat(label: "Kernel", value: Format.percent(system.cpuSystem * 100), swatch: ChartPalette.cpuSystem),
            PerformanceStat(label: "Up for", value: Format.duration(system.uptime)),
        ]
    }
}
