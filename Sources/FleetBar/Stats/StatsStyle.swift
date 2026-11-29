import AppKit
import FleetBarCore
import SwiftUI

// FleetBar's popover and detail window are modelled on the popups of Stats
// (github.com/exelban/stats, MIT, © Serhiy Mytrovtsiy): its default
// colours, type sizes and spacing, redrawn here in SwiftUI.

/// Stats' default colours.
enum StatsPalette {
    // CPU
    static let system = Color(nsColor: .systemRed)
    static let user = Color(nsColor: .systemBlue)
    static let idle = Color(nsColor: .lightGray)
    static let efficiency = Color(nsColor: .systemTeal)
    static let performance = Color(nsColor: .systemIndigo)
    static let superCore = Color(nsColor: .systemOrange)
    /// Linux's iowait and nice, which Stats does not show.
    static let ioWait = Color(nsColor: .systemOrange)
    static let nice = Color(nsColor: .systemGreen)
    // RAM
    static let app = Color(nsColor: .systemBlue)
    static let wired = Color(nsColor: .systemOrange)
    static let compressed = Color(nsColor: .systemPink)
    static let free = Color(nsColor: .lightGray)
    /// Linux's page cache and buffers.
    static let cached = Color(nsColor: .systemTeal)
    static let swap = Color(nsColor: .systemPurple)
    static let pressure = [Color(nsColor: .systemGreen), Color(nsColor: .systemYellow), Color(nsColor: .systemRed)]
    // Disk and network
    static let read = Color(nsColor: .systemBlue)
    static let write = Color(nsColor: .systemRed)
    static let download = Color(nsColor: .systemBlue)
    static let upload = Color(nsColor: .systemRed)
    // Charts and status
    static let chart = Color(nsColor: .controlAccentColor)
    static let ringRemainder = Color(nsColor: .lightGray).opacity(0.5)
    static let chartBox = Color(nsColor: .lightGray).opacity(0.1)
    /// The boxes of the detail window's sections.
    static let paneBox = Color(nsColor: .quaternaryLabelColor).opacity(0.08)
    static let paneBorder = Color(nsColor: .separatorColor).opacity(0.6)
    /// The empty part of a core's column, and a round not yet in the
    /// connectivity grid: a veil of the text colour, grey on light and on
    /// dark backgrounds alike (the under-page colour they had vanished on
    /// dark boxes).
    static let columnTrack = Color.primary.opacity(0.1)
    static let gridEmpty = Color.primary.opacity(0.17)
    static let up = Color(nsColor: .systemGreen)
    static let down = Color(nsColor: .systemRed)
    static let icon = Color(nsColor: .lightGray)

    static func core(_ kind: CoreKind) -> Color {
        switch kind {
        case .efficiency: efficiency
        case .performance: performance
        case .super: superCore
        case .other: chart
        }
    }
}

/// Stats' sizes (its `Constants.Popup`).
enum StatsMetrics {
    static let popupWidth: CGFloat = 264
    static let margin: CGFloat = 8
    static let headerHeight: CGFloat = 42
    static let sectionHeight: CGFloat = 30
    static let rowHeight: CGFloat = 22
    static let portalRowHeight: CGFloat = 16
    static let historyHeight: CGFloat = 70
    static let columnsHeight: CGFloat = 50
}

/// A section title: small, letter-spaced, in the tertiary colour, centred
/// between two hairlines.
struct StatsSectionTitle: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        HStack(spacing: 8) {
            hairline
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .kerning(1)
                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                .lineLimit(1)
                .fixedSize()
            hairline
        }
        .frame(height: StatsMetrics.sectionHeight)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var hairline: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(height: 1)
            .frame(maxWidth: .infinity)
    }
}

/// The popup header: a small icon on the left, the title in the middle and
/// an action on the right.
struct StatsPopupHeader<Leading: View, Trailing: View>: View {
    let title: String
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        ZStack {
            Text(title)
                .font(.system(size: 16))
                .lineLimit(1)
            HStack {
                leading
                Spacer()
                trailing
            }
            .padding(.horizontal, 10)
        }
        .frame(height: StatsMetrics.headerHeight)
        .background(.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
    }
}

/// A light-grey icon button as in Stats' headers.
struct StatsIconButton: View {
    let symbol: String
    let help: String
    var size: CGFloat = 13
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(StatsPalette.icon)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// A row of details: an optional colour square, the label, and the value
/// on the right. `compact` is the size of the combined popup's portals.
struct StatsRow: View {
    var color: Color?
    let label: String
    let value: String
    var help: String?
    var compact = false

    var body: some View {
        HStack(spacing: 5) {
            if let color {
                RoundedRectangle(cornerRadius: compact ? 2 : 3)
                    .fill(color)
                    .frame(width: compact ? 8 : 10, height: compact ? 8 : 10)
            }
            Text(label + ":")
                .font(.system(size: compact ? 11 : 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 6)
            Text(value)
                .font(.system(size: compact ? 12 : 13))
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(height: compact ? StatsMetrics.portalRowHeight : StatsMetrics.rowHeight)
        .help(help ?? "")
        .accessibilityElement(children: .combine)
    }
}

/// Stats' green or red status chip ("UP").
struct StatusChip: View {
    let text: String
    let ok: Bool

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .light))
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 4)
            .frame(minWidth: 50, minHeight: 14)
            .background(ok ? StatsPalette.up : StatsPalette.down, in: RoundedRectangle(cornerRadius: 4))
    }
}

/// A row whose value is a status chip.
struct StatsChipRow: View {
    let label: String
    let chip: String
    let ok: Bool
    var help: String?
    var compact = false

    var body: some View {
        HStack(spacing: 5) {
            Text(label + ":")
                .font(.system(size: compact ? 11 : 12))
                .foregroundStyle(.secondary)
            Spacer(minLength: 6)
            StatusChip(text: chip, ok: ok)
        }
        .frame(height: compact ? StatsMetrics.portalRowHeight + 2 : StatsMetrics.rowHeight)
        .help(help ?? "")
        .accessibilityElement(children: .combine)
    }
}

/// The title of one module in the combined popup, with a small button on
/// the right.
struct StatsPortalHeader: View {
    let title: String
    var help: String = ""
    var action: (() -> Void)?

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
            Spacer(minLength: 4)
            if let action {
                StatsIconButton(symbol: "arrow.up.forward.square", help: help, size: 11, action: action)
            }
        }
        .frame(height: 20)
    }
}

/// A host's reachability as a dot: grey before the first answer, orange
/// after one missed round, red after more.
struct StatusDot: View {
    let failures: Int
    let answered: Bool
    var size: CGFloat = 8

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .accessibilityLabel(failures == 0 ? (answered ? "応答あり" : "取得中") : "応答なし")
    }

    private var color: Color {
        switch failures {
        case 0: answered ? StatsPalette.up : Color(nsColor: .lightGray)
        case 1: Color(nsColor: .systemOrange)
        default: StatsPalette.down
        }
    }
}

extension MemoryBreakdown.Kind {
    /// Activity Monitor's names where it has them.
    var label: String {
        switch self {
        case .used: "使用済み"
        case .app: "アプリ"
        case .wired: "確保"
        case .compressed: "圧縮"
        case .tagStorage: "タグ領域（MTE）"
        case .cached: "キャッシュ"
        case .buffers: "バッファ"
        case .available: "利用可能"
        case .free: "空き"
        }
    }

    /// The full names, for tooltips and the detail window.
    var longLabel: String {
        switch self {
        case .used: "使用済みメモリ"
        case .app: "アプリケーションメモリ"
        case .wired: "確保されているメモリ"
        case .compressed: "圧縮メモリ"
        case .tagStorage: "タグ領域（MTE）"
        case .cached: "キャッシュされたファイル"
        case .buffers: "バッファ"
        case .available: "利用可能"
        case .free: "空きメモリ"
        }
    }

    var color: Color {
        switch self {
        case .used, .app: StatsPalette.app
        case .wired: StatsPalette.wired
        case .compressed: StatsPalette.compressed
        case .tagStorage: Color(nsColor: .systemBrown)
        case .cached, .buffers: StatsPalette.cached
        case .available: Color(nsColor: .systemGreen)
        case .free: StatsPalette.free
        }
    }
}

extension MemoryPressure {
    var label: String {
        switch self {
        case .normal: "正常"
        case .warning: "注意"
        case .critical: "危険"
        }
    }

    /// The segment of the half-circle gauge.
    var segment: Int {
        switch self {
        case .normal: 0
        case .warning: 1
        case .critical: 2
        }
    }

    var color: Color {
        StatsPalette.pressure[segment]
    }
}

enum StatsFormat {
    /// "25%" as the rings print it.
    static func ring(_ fraction: Double) -> String {
        "\(Int((min(1, max(0, fraction.isFinite ? fraction : 0)) * 100).rounded()))%"
    }

    /// "12.5%"; one decimal below 10.
    static func percent(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return value < 10 ? String(format: "%.1f%%", value) : String(format: "%.0f%%", value)
    }

    static let time = Date.FormatStyle()
        .hour(.twoDigits(amPM: .omitted))
        .minute(.twoDigits)
        .second(.twoDigits)
}
