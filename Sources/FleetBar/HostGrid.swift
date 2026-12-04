import FleetBarCore
import SwiftUI

/// The sections of the popover's columns, from the top.
enum PopoverSection: String, CaseIterable, Identifiable {
    case cpu
    case processes
    case gpu
    case memory
    case disk
    case network
    case battery

    var id: String { rawValue }

    /// The detail window's module a section opens, if any.
    var module: StatsModule? {
        switch self {
        case .cpu: .cpu
        case .processes: nil
        case .gpu: .gpu
        case .memory: .memory
        case .disk: .disk
        case .network: .network
        case .battery: .battery
        }
    }

    var title: String {
        module?.label ?? "上位プロセス"
    }

    /// The sections a row is given: those any host has, in this order. A
    /// host without one shows a placeholder there, so the next section
    /// starts on the same line in every column.
    static func shown(for cards: [HostCard]) -> [PopoverSection] {
        allCases.filter { section in
            section.always || cards.contains { section.has($0.reading) }
        }
    }

    /// CPU, memory and the network are read on every host.
    private var always: Bool {
        self == .cpu || self == .memory || self == .network
    }

    /// Whether a host's reading has what the section shows.
    func has(_ reading: HostReading?) -> Bool {
        guard let reading else { return false }
        switch self {
        case .cpu, .memory, .network: return true
        case .processes: return !reading.topProcesses.isEmpty
        case .gpu: return !reading.gpus.isEmpty
        case .disk: return !reading.disks.isEmpty
        case .battery: return reading.battery != nil
        }
    }
}

/// The popover's hosts as Stats' combined popup: one column per host and
/// one row per section. A row is as tall as its tallest cell, so each
/// section's title, and the rows the hosts share inside it, start on the
/// same line in every column; a host without a section shows a quiet
/// placeholder in its row. A Grid sizes its rows itself, without a measure
/// fed back into a frame.
struct HostGrid: View {
    let cards: [HostCard]
    /// Opens a host's detail window, at a module or where it was.
    var open: (_ host: String, _ module: StatsModule?) -> Void = { _, _ in }
    /// Removes a host from hosts.json; nil leaves the item out.
    var remove: ((String) -> Void)?
    /// Where each section's title sits, for `--check-windows` and tests.
    var sectionTops: SectionTops?

    static let coordinateSpace = "hostGrid"

    var body: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 1, verticalSpacing: 6) {
            GridRow {
                ForEach(cards) { card in
                    column(card) {
                        HostHeaderCell(card: card) { open(card.host.name, nil) }
                    }
                }
            }
            ForEach(PopoverSection.shown(for: cards)) { section in
                GridRow {
                    ForEach(cards) { card in
                        column(card) {
                            SectionCell(section: section, card: card) { module in
                                open(card.host.name, module)
                            }
                            .modifier(SectionTopProbe(place: SectionPlace(host: card.host.name, section: section), enabled: sectionTops != nil))
                        }
                    }
                }
            }
        }
        .padding(.vertical, 6)
        .background(alignment: .topLeading) {
            separators
        }
        .coordinateSpace(.named(Self.coordinateSpace))
        .onPreferenceChange(SectionTopKey.self) { tops in
            MainActor.assumeIsolated {
                sectionTops?.record(tops)
            }
        }
    }

    /// One host's cell of a row: the column's width, a click opens the
    /// host's detail window, and its menu.
    private func column(_ card: HostCard, @ViewBuilder content: () -> some View) -> some View {
        content()
            .frame(width: StatsMetrics.popupWidth - 2 * StatsMetrics.margin, alignment: .topLeading)
            .padding(.horizontal, StatsMetrics.margin)
            .contentShape(Rectangle())
            .onTapGesture { open(card.host.name, nil) }
            .contextMenu {
                Button("詳細ウィンドウを開く") {
                    open(card.host.name, nil)
                }
                if let remove {
                    Button("「\(card.host.name)」を削除", role: .destructive) {
                        remove(card.host.name)
                    }
                }
            }
    }

    /// The hairlines between the columns, which have fixed widths.
    private var separators: some View {
        HStack(spacing: 0) {
            ForEach(cards.indices, id: \.self) { index in
                if index > 0 {
                    Rectangle()
                        .fill(Color(nsColor: .separatorColor))
                        .frame(width: 1)
                }
                Color.clear
                    .frame(width: StatsMetrics.popupWidth)
            }
        }
    }
}

/// A host's name and state at the top of its column, and why it does not
/// answer when it does not.
struct HostHeaderCell: View {
    let card: HostCard
    var open: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                StatusDot(failures: card.consecutiveFailures, answered: card.reading != nil)
                Text(card.host.name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .help(card.reading.map { "\($0.hostname) · \($0.release) · 起動してから \(Format.uptime($0.uptimeSeconds))" } ?? card.host.name)
                Spacer(minLength: 4)
                if let date = card.reading?.date {
                    Text(date, format: StatsFormat.time)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                        .help("最後のラウンド")
                }
                Button {
                    open()
                } label: {
                    Text("詳細")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .help("「\(card.host.name)」の詳細ウィンドウを開きます（列のクリックや右クリックでも開きます）")
            }
            .frame(height: 24)
            if card.consecutiveFailures > 0 {
                failureNote
            }
        }
    }

    private var failureNote: some View {
        var text = "応答なし（\(card.consecutiveFailures)回連続）"
        if let attempt = card.lastAttempt {
            text += " · 最終試行 \(attempt.formatted(StatsFormat.time))"
        }
        return Text(text)
            .font(.system(size: 11))
            .foregroundStyle(card.consecutiveFailures >= MenuBarIcon.warningThreshold ? StatsPalette.down : Color(nsColor: .systemOrange))
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// One section of one host: its portal, or its title over a quiet note
/// when the host has nothing for it.
struct SectionCell: View {
    let section: PopoverSection
    let card: HostCard
    var open: (StatsModule?) -> Void = { _ in }

    var body: some View {
        if let reading = card.reading, section.has(reading) {
            portal(reading)
        } else {
            placeholder
        }
    }

    @ViewBuilder
    private func portal(_ reading: HostReading) -> some View {
        switch section {
        case .cpu:
            CPUPortal(reading: reading, history: card.cpuHistory) { open(.cpu) }
        case .processes:
            // This Mac's sampler, here or as a Mac's agent, names only the
            // user's own processes in the card, whatever the detail
            // window's table lists.
            ProcessesPortal(processes: reading.topProcesses, isLocal: card.host.isLocal, ownOnly: card.host.isLocal || (reading.kernel == "Darwin" && card.agentStatus?.isInUse == true))
        case .gpu:
            if let gpu = reading.gpus.first {
                GPUPortal(gpu: gpu) { open(.gpu) }
            }
        case .memory:
            MemoryPortal(reading: reading) { open(.memory) }
        case .disk:
            if let disk = reading.disks.first {
                DiskPortal(disk: disk, io: reading.diskIO, history: card.diskHistory) { open(.disk) }
            }
        case .network:
            NetworkPortal(reading: reading, history: card.networkHistory, connectivity: card.connectivity, isLocal: card.host.isLocal) { open(.network) }
        case .battery:
            if let battery = reading.battery {
                BatteryPortal(battery: battery) { open(.battery) }
            }
        }
    }

    private var placeholder: some View {
        VStack(alignment: .leading, spacing: 2) {
            if section == .processes {
                StatsSectionTitle(section.title)
            } else {
                StatsPortalHeader(title: section.title, help: "詳細ウィンドウで\(section.title)を開きます", action: section.module.map { module in { open(module) } })
            }
            Text(note)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(height: StatsMetrics.portalRowHeight)
        }
    }

    private var note: String {
        if card.reading != nil { return "データなし" }
        return card.consecutiveFailures > 0 ? "接続できません" : "取得中…"
    }
}

/// A section of one host's column.
struct SectionPlace: Hashable, Sendable {
    var host: String
    var section: PopoverSection
}

/// The top of each section's cell in the grid, as last laid out. Only
/// `--check-windows` and tests ask for it; it feeds nothing back into the
/// layout.
@MainActor
final class SectionTops {
    private(set) var tops: [SectionPlace: CGFloat] = [:]

    func record(_ tops: [SectionPlace: CGFloat]) {
        self.tops = tops
    }

    /// Each section's tops in the columns, and how far apart they are.
    func spreads() -> [(section: PopoverSection, tops: [CGFloat], spread: CGFloat)] {
        PopoverSection.allCases.compactMap { section in
            let values = tops.filter { $0.key.section == section }.sorted { $0.key.host < $1.key.host }.map(\.value)
            guard let low = values.min(), let high = values.max() else { return nil }
            return (section, values, high - low)
        }
    }
}

private struct SectionTopKey: PreferenceKey {
    static let defaultValue: [SectionPlace: CGFloat] = [:]

    static func reduce(value: inout [SectionPlace: CGFloat], nextValue: () -> [SectionPlace: CGFloat]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// Reports a cell's top in the grid while a check or a test asks.
private struct SectionTopProbe: ViewModifier {
    let place: SectionPlace
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.background {
                GeometryReader { proxy in
                    Color.clear.preference(key: SectionTopKey.self, value: [place: proxy.frame(in: .named(HostGrid.coordinateSpace)).minY])
                }
            }
        } else {
            content
        }
    }
}
