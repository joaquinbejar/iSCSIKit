import SwiftUI

/// What the list and the panel say about a disk.
struct DiskSummary {
    var mark: Mark
    var title: String
    /// The reason, or where to find the disk.
    var detail: String?
    /// It says what is wrong, not only where the disk is.
    var isProblem: Bool

    var needsAttention: Bool { mark == .attention }

    init(_ status: Control.Target?, isReplaced: Bool) {
        let problem = status?.problem.map(DaemonController.localized)
        isProblem = problem != nil || isReplaced
        let replaced = String(localized: "Different disk or size than before")
        let both = isReplaced ? [problem, replaced].compactMap { $0 }.joined(separator: "\n") : problem
        switch status?.state ?? .disconnected {
        case .connecting:
            (mark, title, detail) = (.busy, String(localized: "Connecting…"), problem)
        case .disconnecting:
            (mark, title, detail) = (.busy, String(localized: "Disconnecting…"), problem)
        case .reconnecting:
            (mark, title, detail) = (.attention, String(localized: "Connection lost. Trying again…"),
                                     both)
        case .failed:
            (mark, title, detail) = (.attention, String(localized: "Not connected. Trying again…"),
                                     both)
        case .connected where isReplaced:
            (mark, title, detail) = (.attention, replaced,
                                     problem ?? String(localized: "Read only. Disconnect it to accept the new disk."))
        case .disconnected where isReplaced:
            (mark, title, detail) = (.attention, replaced, problem
                                     ?? String(localized: "Disconnected. See its details to accept the new disk."))
        // The others are tried right after the first one.
        case .connected where status?.paths?.contains(false) == true
            && status?.activity.map({ $0.since < Date(timeIntervalSinceNow: -10) }) == true:
            isProblem = true
            (mark, title, detail) = (.attention, String(localized: "Connected"),
                                     problem ?? String(localized: "One of its network paths does not work"))
        case .connected:
            (mark, title, detail) = (.ok, String(localized: "Connected"), problem ?? status.flatMap(Self.place))
        case .disconnected:
            (mark, title, detail) = (.off, String(localized: "Disconnected"), problem)
        }
    }

    static func place(_ status: Control.Target) -> String? {
        if !status.volumes.isEmpty {
            return String(localized: "In Finder: \(status.volumes.map(\.volumeName).formatted())")
        }
        return status.disk.map { String(localized: "No volume mounted. In Disk Utility: \($0)") }
    }
}

extension String {
    var volumeName: String { (self as NSString).lastPathComponent }
}

struct DiskRow<Buttons: View>: View {
    let name: String
    let summary: DiskSummary
    let isWritable: Bool
    /// Nil while it is not connected.
    let samples: [DaemonController.Sample]?
    let showsChart: Bool
    @ViewBuilder var buttons: Buttons

    var body: some View {
        HStack(spacing: 12) {
            StatusIcon(mark: summary.mark)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(name).font(.headline).lineLimit(1).truncationMode(.middle).help(name)
                    AccessLabel(isWritable: isWritable).fixedSize()
                }
                Text(summary.title)
                if let detail = summary.detail {
                    Text(detail).font(.subheadline).foregroundStyle(summary.isProblem ? .primary : .secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let samples {
                if showsChart { Sparkline(samples: samples).frame(width: 96, height: 24) }
                speeds(samples.last?.speed)
            }
            HStack(spacing: 8) { buttons }
                .fixedSize()
        }
        .padding(.vertical, 8)
        .frame(minHeight: 60)
    }

    private func speeds(_ speed: Control.Speed?) -> some View {
        Grid(alignment: .trailing, horizontalSpacing: 8, verticalSpacing: 4) {
            GridRow {
                Text("Read").foregroundStyle(.secondary).gridColumnAlignment(.leading)
                Text((speed?.read ?? 0).asSpeed).bold().frame(minWidth: 64, alignment: .trailing)
            }
            GridRow {
                Text("Write").foregroundStyle(.secondary)
                Text((speed?.write ?? 0).asSpeed).bold()
            }
        }
        .font(.subheadline)
        .monospacedDigit()
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

struct AccessLabel: View {
    let isWritable: Bool

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: isWritable ? "pencil" : "lock.fill").imageScale(isWritable ? .medium : .small).accessibilityHidden(true)
            if isWritable { Text("Read and write") } else { Text("Read only") }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
}

/// The last five minutes: reading above the line, writing below, both to the
/// same scale. The figures are beside it.
private struct Sparkline: View {
    let samples: [DaemonController.Sample]
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        Canvas { context, size in
            let read = samples.map(\.speed.read).max() ?? 0, write = samples.map(\.speed.write).max() ?? 0
            let height = size.height - 1
            let scale = height / max(read + write, 1_000_000)
            let base = read + write == 0 ? size.height / 2 : 0.5 + height * read / (read + write)
            let end = samples.last?.date ?? .now
            func area(_ value: (Control.Speed) -> Double) -> Path {
                Path { path in
                    for sample in samples {
                        let x = size.width * (1 + sample.date.timeIntervalSince(end) / DaemonController.historyLength)
                        if path.isEmpty { path.move(to: CGPoint(x: x, y: base)) }
                        path.addLine(to: CGPoint(x: x, y: base + value(sample.speed) * scale))
                    }
                    if !path.isEmpty { path.addLine(to: CGPoint(x: size.width, y: base)) }
                }
            }
            let selected = prominence == .increased
            context.fill(area { -$0.read }, with: .style(selected ? AnyShapeStyle(.primary) : AnyShapeStyle(Color.chartRead)))
            context.fill(area { $0.write }, with: .style(selected ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.chartWrite)))
            context.stroke(Path { $0.move(to: CGPoint(x: 0, y: base)); $0.addLine(to: CGPoint(x: size.width, y: base)) },
                           with: .style(.secondary), lineWidth: 1)
        }
        .accessibilityHidden(true)
    }
}
