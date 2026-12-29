import Charts
import SwiftUI

/// What one disk is doing, and what it has done since it was connected.
struct ActivityView: View {
    let key: String
    @ObservedObject var store: TargetStore
    @ObservedObject var daemon: DaemonController
    @State private var pointed: Date?

    private var samples: [DaemonController.Sample] { daemon.history[key] ?? [] }
    private var activity: Control.Activity? { daemon.reply?.targets.first { $0.key == key }?.activity }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let activity {
                chart("Read", \.read)
                chart("Write", \.write)
                Divider()
                totals(activity)
            } else {
                ContentUnavailableView("Not Connected", systemImage: "externaldrive",
                                       description: Text("Connect this target to see its activity."))
            }
        }
        .padding()
        .frame(minWidth: 440, minHeight: 400)
        .navigationTitle(name)
    }

    private var name: String {
        store.targets.first { KnownDisks.key(url: $0.url) == key }?.name ?? key
    }

    /// Both charts share it, so that they can be compared.
    private var top: Double {
        max(1_000_000, samples.map { max($0.speed.read, $0.speed.write) }.max() ?? 0) * 1.1
    }

    private func chart(_ title: LocalizedStringKey, _ value: KeyPath<Control.Speed, Double>) -> some View {
        let end = samples.last?.date ?? .now
        let shown = pointed.flatMap { date in
            samples.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
        }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.headline)
                Spacer()
                if let shown {
                    Text(shown.date, format: .dateTime.hour().minute().second()).foregroundStyle(.secondary)
                }
                Text(((shown ?? samples.last)?.speed[keyPath: value] ?? 0).asSpeed)
            }
            .monospacedDigit()
            Chart {
                ForEach(samples) { sample in
                    LineMark(x: .value("Time", sample.date), y: .value("Speed", sample.speed[keyPath: value]))
                }
                .lineStyle(StrokeStyle(lineWidth: 2, lineJoin: .round))
                if let shown { RuleMark(x: .value("Time", shown.date)).foregroundStyle(.secondary) }
            }
            .chartXScale(domain: end.addingTimeInterval(-DaemonController.historyLength)...end)
            .chartYScale(domain: 0...top)
            .chartXAxis {
                AxisMarks(values: .stride(by: .minute)) {
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.hour().minute())
                }
            }
            .chartYAxis {
                AxisMarks(values: .automatic(desiredCount: 3)) { mark in
                    AxisGridLine()
                    AxisValueLabel { Text((mark.as(Double.self) ?? 0).asSpeed) }
                }
            }
            .chartXSelection(value: $pointed)
            .frame(minHeight: 90)
        }
    }

    private func totals(_ activity: Control.Activity) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 6) {
            total("Connected since", activity.since.formatted(date: .abbreviated, time: .shortened))
            total("Data read", activity.read.bytes.asSize)
            total("Data written", activity.write.bytes.asSize)
            total("Average response", activity.response.map(\.asMilliseconds) ?? "–")
            total("Times reconnected", activity.reconnections.formatted())
            total("Commands without an answer", activity.failures.formatted())
        }
        .monospacedDigit()
    }

    private func total(_ title: LocalizedStringKey, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }
}

extension Double {
    var asSpeed: String {
        String(localized: "\(Int64(self).formatted(.byteCount(style: .decimal, spellsOutZero: false)))/s")
    }
    var asMilliseconds: String {
        Measurement(value: self * 1000, unit: UnitDuration.milliseconds)
            .formatted(.measurement(width: .abbreviated, usage: .asProvided,
                                    numberFormatStyle: .number.precision(.fractionLength(1))))
    }
}

extension UInt64 {
    var asSize: String { Int64(clamping: self).formatted(.byteCount(style: .decimal, spellsOutZero: false)) }
}
