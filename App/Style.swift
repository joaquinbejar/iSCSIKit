import SwiftUI

/// What the system has no color for. Each pair keeps a contrast of 3:1 or more
/// on its background, in light and in dark.
extension Color {
    static let statusOK = Color(light: 0x1B7A35, dark: 0x32D25B)
    static let statusAttention = Color(light: 0xA84B00, dark: 0xFFA12B)
    static let statusError = Color(light: 0xC4221F, dark: 0xFF7A72)
    static let chartRead = Color(light: 0x00737D, dark: 0x3CC4CF)
    static let chartWrite = Color(light: 0x9A3A78, dark: 0xE58AC4)
    static let noticeInfo = Color(light: 0xEFF1F4, dark: 0x2D2F33)
    static let noticeAttention = Color(light: 0xFFF1DF, dark: 0x3A2C18)
    static let noticeError = Color(light: 0xFDEAE9, dark: 0x432524)

    private init(light: UInt32, dark: UInt32) {
        self.init(nsColor: NSColor(name: nil) { look in
            let hex = look.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}

/// The state of something. Each one has its own shape, and a text beside it.
enum Mark {
    case ok, attention, error, info, busy, off
}

struct StatusIcon: View {
    let mark: Mark
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        Group {
            switch mark {
            case .ok: icon("checkmark.circle.fill", .statusOK)
            case .attention: icon("exclamationmark.triangle.fill", .statusAttention)
            case .error: icon("xmark.octagon.fill", .statusError)
            case .info: icon("info.circle.fill", .secondary)
            case .off: icon("circle.dashed", .secondary)
            case .busy: ProgressView().controlSize(.small)
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }

    private func icon(_ name: String, _ color: Color) -> some View {
        // On the accent color of a selected row only the text color reads well.
        Image(systemName: name).foregroundStyle(prominence == .increased ? .primary : color)
    }
}

/// A text with its state in front, as long as it needs to be.
struct Message: View {
    let mark: Mark
    let text: String

    init(_ mark: Mark, _ text: String) {
        self.mark = mark
        self.text = text
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            StatusIcon(mark: mark).alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Something about the whole app, at the top of the window.
struct Notice<Action: View>: View {
    let mark: Mark
    var title: String?
    var detail: String?
    @ViewBuilder var action: Action

    var body: some View {
        HStack(spacing: 12) {
            StatusIcon(mark: mark)
            VStack(alignment: .leading, spacing: 4) {
                if let title { Text(title).font(.headline) }
                if let detail { Text(detail).textSelection(.enabled) }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            action
        }
        .padding(12)
        .background(background, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }

    private var background: Color {
        switch mark {
        case .attention: .noticeAttention
        case .error: .noticeError
        default: .noticeInfo
        }
    }
}
