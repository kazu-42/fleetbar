import FleetBarCore
import SwiftUI

// The modules of Stats' "Combined modules" popup ("portals"), one host's
// figures each. They take plain values, so the screenshot renderer can
// draw them too.

struct CPUPortal: View {
    let reading: HostReading
    /// CPU percent of the last rounds, for hosts without per-core values.
    let history: [Double]
    var open: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            StatsPortalHeader(title: StatsModule.cpu.label, help: "詳細ウィンドウで CPU を開きます", action: open)
            HStack(spacing: 10) {
                RingGauge(parts: Figures.cpuParts(reading), text: StatsFormat.ring(reading.cpuPercent / 100))
                    .frame(width: 60, height: 60)
                    .help("CPU 使用率。赤がシステム、青がユーザー")
                FigureList(figures: rows, compact: true)
            }
            .padding(.vertical, 2)
            if reading.coreUsage.isEmpty {
                AreaHistory(values: history, capacity: HostWorker.historyLength, upperBound: 100, label: "100%")
                    .frame(height: 30)
                    .help("直近\(HostWorker.historyLength)回の CPU 使用率（0〜100%）")
            } else {
                CoreColumns(usage: reading.coreUsage, kinds: reading.coreKinds)
                    .frame(height: 30)
                    .help("論理コアごとの使用率（0〜100%）")
            }
        }
    }

    /// System and user, then the use of each kind of core as Stats shows
    /// E-cores and P-cores (idle without kinds), and the load.
    private var rows: [Figure] {
        var rows = Figures.cpuShares(reading, full: false)
        let kinds = Figures.cpuKinds(reading)
        if !kinds.isEmpty {
            rows.removeAll { $0.label == "アイドル" }
            rows += kinds
        }
        rows.append(Figure(label: "平均負荷", value: Format.load(reading.load1), help: "1分の平均負荷"))
        return rows
    }
}

struct GPUPortal: View {
    let gpu: GPUReading
    var open: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            StatsPortalHeader(title: StatsModule.gpu.label, help: "詳細ウィンドウで GPU を開きます", action: open)
            HStack(spacing: 10) {
                RingGauge(parts: [.init(value: (gpu.deviceUtilization ?? 0) / 100, color: StatsPalette.chart)])
                    .frame(width: 60, height: 60)
                FigureList(figures: Figures.gpu(gpu, compact: true).filter { $0.label != "モデル" }, compact: true)
            }
            .padding(.vertical, 2)
        }
    }
}

struct MemoryPortal: View {
    let reading: HostReading
    var open: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            StatsPortalHeader(title: StatsModule.memory.label, help: "詳細ウィンドウでメモリを開きます", action: open)
            HStack(spacing: 10) {
                RingGauge(parts: Figures.memoryParts(reading), text: StatsFormat.ring(reading.memoryFraction))
                    .frame(width: 60, height: 60)
                    .help(reading.memoryBreakdown?.parts.contains { $0.kind == .app } == true
                        ? "青がアプリ、橙が確保、桃が圧縮"
                        : "物理メモリのうち使用中の割合")
                FigureList(figures: Figures.memorySummary(reading), compact: true)
            }
            .padding(.vertical, 2)
        }
    }
}

struct DiskPortal: View {
    let disk: DiskUsage
    /// The disks' rates now and over the last rounds; empty before the
    /// host has reported any.
    var io: DiskIO?
    var history: [DiskPoint] = []
    var open: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            StatsPortalHeader(title: StatsModule.disk.label, help: "詳細ウィンドウでディスクを開きます", action: open)
            HStack(spacing: 10) {
                RingGauge(parts: Figures.diskParts(disk), text: StatsFormat.ring(disk.percent / 100))
                    .frame(width: 60, height: 60)
                FigureList(figures: Figures.disk(disk), compact: true)
            }
            .padding(.vertical, 2)
            if io != nil || history.contains(where: { $0.read != nil }) {
                let writes = history.map(\.write)
                let reads = history.map(\.read)
                HStack(spacing: 8) {
                    FigureList(figures: Figures.diskRates(io), compact: true)
                        .frame(width: 140)
                    MirroredHistory(
                        upper: writes,
                        lower: reads,
                        capacity: HostWorker.historyLength,
                        scale: MirroredScale(upper: writes.compactMap(\.self), lower: reads.compactMap(\.self)),
                        upperColor: StatsPalette.write,
                        lowerColor: StatsPalette.read
                    )
                    .frame(height: 34)
                    .help("直近\(HostWorker.historyLength)回。上が書き込み、下が読み込みで、左上と左下がそれぞれの目盛りの上限")
                }
            }
        }
    }
}

/// This Mac's battery: its level as Stats draws it, the state and health.
struct BatteryPortal: View {
    let battery: BatteryReading
    var open: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            StatsPortalHeader(title: StatsModule.battery.label, help: "詳細ウィンドウでバッテリーを開きます", action: open)
            HStack(spacing: 10) {
                BatteryGlyph(level: battery.level, charging: battery.isCharging, onPower: battery.onAC)
                    .frame(width: 60, height: 26)
                    .frame(width: 60, height: 50)
                FigureList(figures: Figures.battery(battery, compact: true), compact: true)
            }
            .padding(.vertical, 2)
        }
    }
}

struct NetworkPortal: View {
    let reading: HostReading
    let history: [NetworkPoint]
    /// Whether each of the last rounds answered, oldest first.
    let answered: [Bool]
    let isLocal: Bool
    var open: (() -> Void)?

    /// Rounds in the grid: 30 columns of 3, as Stats draws it.
    static let gridCells = HostWorker.connectivityLength

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            StatsPortalHeader(title: StatsModule.network.label, help: "詳細ウィンドウでネットワークを開きます", action: open)
            HStack(spacing: 8) {
                FigureList(figures: Figures.traffic(reading), compact: true)
                    .frame(width: 118)
                MirroredHistory(
                    upper: history.map(\.transmit),
                    lower: history.map(\.receive),
                    capacity: HostWorker.historyLength,
                    scale: MirroredScale(upper: history.map(\.transmit), lower: history.map(\.receive))
                )
                .frame(height: 34)
                .help("直近\(HostWorker.historyLength)回。上が送信、下が受信で、左上と左下がそれぞれの目盛りの上限")
            }
            if let address = reading.primaryInterface?.localAddress {
                StatsRow(label: "ローカル IP", value: address, help: reading.primaryInterface.map { "\($0.name) のアドレス" }, compact: true)
            }
            if !isLocal {
                ConnectivityGridView(cells: ConnectivityGrid.cells(answered, count: Self.gridCells))
                    .frame(height: 13)
                    .help("直近\(Self.gridCells)回のラウンド。緑は応答、赤は応答なし")
            }
        }
    }
}

/// The busiest processes under a section title. This Mac's list in the
/// popover is the user's own processes only.
struct ProcessesPortal: View {
    let processes: [ProcessUsage]
    let isLocal: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            StatsSectionTitle(isLocal ? "上位プロセス（自分のプロセス）" : "上位プロセス")
                .help(isLocal ? Self.localNote : "")
            StatsProcessList(processes: processes, columns: [.cpu, .memory], isLocal: isLocal, limit: 3)
        }
    }

    static let localNote = "This Mac のここでの一覧は、このユーザーのプロセスだけです（macOS はほかのユーザーのプロセスを見せません）。WindowServer などを含む全プロセスは詳細ウィンドウにあります。"
}
