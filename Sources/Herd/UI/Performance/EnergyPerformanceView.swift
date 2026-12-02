import SwiftUI

struct EnergyPerformanceView: View {
    let context: PerformanceContext
    let usage: [AppUsage]
    let otherHardware: Double

    private static let secondsPerHour = 3_600.0

    var body: some View {
        if let power = context.system.power {
            PerformanceHeader(
                title: "Energy",
                value: Format.watts(power.systemWatts ?? power.packageWatts),
                caption: Text(power.systemWatts == nil ? "Chip" : "Whole Mac"),
                stats: stats(power)
            )
            PerformanceChart(
                title: "Power use",
                series: powerSeries,
                unit: .watts,
                context: context,
                contributors: .energy
            )
            EnergyTodayCard(usage: usage, otherHardware: otherHardware)
        } else {
            SectionMessage(title: PerformanceCopy.unavailable, symbol: PerformanceSection.energy.symbol)
        }
    }

    private var hasNeuralEngine: Bool { context.system.power?.hasNeuralEngine ?? true }

    private var powerSeries: [ChartSeries] {
        let points = context.points
        var layers = [
            ChartLayer(name: "CPU", color: ChartPalette.cpuPower, values: points.map { $0.cpuWatts ?? 0 }),
            ChartLayer(name: "GPU", color: ChartPalette.gpuPower, values: points.map { $0.gpuWatts ?? 0 }),
        ]
        if hasNeuralEngine {
            layers.append(ChartLayer(name: "Neural Engine", color: ChartPalette.anePower, values: points.map { $0.aneWatts ?? 0 }))
        }
        if points.contains(where: { $0.dramWatts != nil }) {
            layers.append(ChartLayer(name: "Memory", color: ChartPalette.dramPower, values: points.map { $0.dramWatts ?? 0 }))
        }
        let stack = ChartSeries.stacked(layers)
        let system = ChartSeries(name: "Whole Mac", color: ChartPalette.total, values: points.map(\.systemWatts), fill: .none, lineWidth: 1.25)
        return system.hasData ? stack + [system] : stack
    }

    private func stats(_ power: PowerReading) -> [PerformanceStat] {
        let used = context.total { point in
            point.systemWatts ?? point.cpuWatts.map { $0 + (point.gpuWatts ?? 0) + (point.aneWatts ?? 0) }
        }
        let memory = power.dramWatts.map { PerformanceStat(label: "Memory", value: Format.watts($0), swatch: ChartPalette.dramPower) }
        let neuralEngine = power.hasNeuralEngine
            ? PerformanceStat(label: "Neural Engine", value: Format.watts(power.aneWatts), swatch: ChartPalette.anePower)
            : nil
        return [
            PerformanceStat(label: "CPU", value: Format.watts(power.cpuWatts), swatch: ChartPalette.cpuPower),
            PerformanceStat(label: "GPU", value: Format.watts(power.gpuWatts), swatch: ChartPalette.gpuPower),
            neuralEngine,
            memory,
            PerformanceStat(label: "Used", value: PerformanceFormat.wattHours(used / Self.secondsPerHour)),
        ].compactMap { $0 }
    }
}

private struct EnergyTodayCard: View {
    let usage: [AppUsage]
    let otherHardware: Double

    private static let rowLimit = 15
    private static let numberWidth: CGFloat = 84

    var body: some View {
        PerformanceCard(title: "Today by app") {
            if usage.isEmpty {
                ChartMessage(text: PerformanceCopy.collecting, height: 80)
            } else {
                table
            }
        }
    }

    private var table: some View {
        Grid(alignment: .leading, horizontalSpacing: Theme.groupSpacing, verticalSpacing: Theme.itemSpacing) {
            GridRow {
                Text("App")
                numberHeader("Energy")
                numberHeader("CPU time")
                numberHeader("Network")
                numberHeader("Disk")
            }
            .font(.captionText)
            .foregroundStyle(.secondary)
            Divider()
            ForEach(usage.prefix(Self.rowLimit)) { row in
                GridRow {
                    UsageAppLabel(usage: row)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    number(PerformanceFormat.wattHours(row.energyWattHours))
                    number(PerformanceFormat.cpuTime(row.cpuSeconds))
                    number(PerformanceFormat.bytes(row.networkBytes))
                    number(PerformanceFormat.bytes(row.diskBytes))
                }
            }
            if otherHardware > 0 {
                GridRow {
                    Label("Display, radios and other hardware", systemImage: "display")
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    number(PerformanceFormat.wattHours(otherHardware))
                    number(PerformanceFormat.missing)
                    number(PerformanceFormat.missing)
                    number(PerformanceFormat.missing)
                }
                .foregroundStyle(.secondary)
            }
        }
    }

    private func numberHeader(_ title: String) -> some View {
        Text(title)
            .frame(minWidth: Self.numberWidth, alignment: .trailing)
            .gridColumnAlignment(.trailing)
    }

    private func number(_ value: String) -> some View {
        Text(value)
            .font(.metric)
            .frame(minWidth: Self.numberWidth, alignment: .trailing)
    }
}
