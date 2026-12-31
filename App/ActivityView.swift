import Charts
import SwiftUI

/// The window of one disk: what it is doing, and what it has done since it was
/// connected. Several of them can be compared.
struct ActivityView: View {
    let key: String
    @ObservedObject var store: TargetStore
    @ObservedObject var daemon: DaemonController
    @State private var isWide = true

    var body: some View {
        let status = daemon.reply?.targets.first { $0.key == key }
        let target = store.targets.first { KnownDisks.key(url: $0.url) == key }
        let summary = DiskSummary(status, isReplaced: target.map(store.isReplaced) ?? false)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Message(summary.mark, status?.state == .connected && summary.mark == .ok && status?.writable == false
                        ? String(localized: "Connected, read only") : summary.title)
                if let activity = status?.activity {
                    ActivityCharts(samples: daemon.history[key] ?? [], isWide: isWide)
                    Divider()
                    ActivityTotals(activity: activity, isWide: isWide)
                } else if [nil, .disconnected].contains(status?.state) {
                    Text("Connect this disk to see its activity.").foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
        .onGeometryChange(for: Bool.self) { $0.size.width >= 600 } action: { isWide = $0 }
        .frame(minWidth: 400, minHeight: 200)
        .navigationTitle(target?.name ?? key)
    }
}

/// Both charts share the scale and the moment pointed at, to be compared.
struct ActivityCharts: View {
    let samples: [DaemonController.Sample]
    var isWide = false
    @State private var pointed: Date?

    var body: some View {
        let layout = isWide ? AnyLayout(HStackLayout(alignment: .top, spacing: 24))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
        layout {
            chart(String(localized: "Read"), \.read, .chartRead)
            chart(String(localized: "Write"), \.write, .chartWrite)
        }
    }

    private var top: Double {
        max(1_000_000, samples.map { max($0.speed.read, $0.speed.write) }.max() ?? 0) * 1.1
    }

    private func chart(_ title: String, _ value: KeyPath<Control.Speed, Double>, _ color: Color) -> some View {
        let end = samples.last?.date ?? .now
        let shown = pointed.flatMap { date in
            samples.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
        }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: title + (shown.map { ", " + $0.date.formatted(date: .omitted, time: .standard) } ?? ""))
                Spacer()
                Text(((shown ?? samples.last)?.speed[keyPath: value] ?? 0).asSpeed)
            }
            .font(.headline)
            .monospacedDigit()
            Chart {
                ForEach(samples) { sample in
                    LineMark(x: .value("Time", sample.date), y: .value("Speed", sample.speed[keyPath: value]))
                }
                .lineStyle(StrokeStyle(lineWidth: 1.5, lineJoin: .round))
                .foregroundStyle(color)
                if let shown { RuleMark(x: .value("Time", shown.date)).foregroundStyle(.secondary) }
            }
            .chartXScale(domain: end.addingTimeInterval(-DaemonController.historyLength)...end)
            .chartYScale(domain: 0...top)
            .chartXAxis {
                AxisMarks(values: .stride(by: .minute, count: 2)) {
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
            .frame(height: 96)
            .accessibilityLabel(title)
        }
    }
}

struct ActivityTotals: View {
    let activity: Control.Activity
    var isWide = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Since it was connected").font(.headline)
            let layout = isWide ? AnyLayout(HStackLayout(alignment: .top, spacing: 24))
                : AnyLayout(VStackLayout(spacing: 8))
            layout {
                VStack(spacing: 8) {
                    total("Connected since", activity.since.formatted(date: .abbreviated, time: .shortened))
                    total("Data read", activity.read.bytes.asSize)
                    total("Data written", activity.write.bytes.asSize)
                }
                VStack(spacing: 8) {
                    total("Average response", activity.response.map(\.asMilliseconds) ?? "–")
                    total("Times reconnected", activity.reconnections.formatted())
                    total("Commands without an answer", activity.failures.formatted())
                }
            }
            .monospacedDigit()
        }
    }

    private func total(_ title: LocalizedStringKey, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }
}

extension Double {
    var asSpeed: String {
        String(localized: "\(UInt64(self).asSize)/s")
    }
    var asMilliseconds: String {
        Measurement(value: self * 1000, unit: UnitDuration.milliseconds)
            .formatted(.measurement(width: .abbreviated, usage: .asProvided,
                                    numberFormatStyle: .number.precision(.fractionLength(1))))
    }
}

extension UInt64 {
    var asSize: String {
        Int64(clamping: self).formatted(.byteCount(style: .decimal, allowedUnits: [.kb, .mb, .gb, .tb, .pb],
                                                   spellsOutZero: false))
    }
}
