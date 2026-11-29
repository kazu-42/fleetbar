import FleetBarCore
import SwiftUI

/// The modules of the popover's columns and of the detail window.
enum StatsModule: String, CaseIterable, Identifiable, Hashable {
    case cpu
    case gpu
    case memory
    case disk
    case network
    /// Temperatures a server's agent reads without root (hwmon).
    case sensors
    case battery

    var id: String { rawValue }

    var label: String {
        switch self {
        case .cpu: "CPU"
        case .gpu: "GPU"
        case .memory: "メモリ"
        case .disk: "ディスク"
        case .network: "ネットワーク"
        case .sensors: "センサー"
        case .battery: "バッテリー"
        }
    }

    /// Stats' SF Symbols for its modules.
    var symbol: String {
        switch self {
        case .cpu: "cpu.fill"
        case .gpu: "tv"
        case .memory: "memorychip"
        case .disk: "opticaldiscdrive"
        case .network: "network"
        case .sensors: "thermometer.medium"
        case .battery: "battery.100"
        }
    }
}

/// One line of figures: a colour square (or none), a label and a value.
struct Figure: Identifiable {
    var color: Color?
    var label: String
    var value: String
    var help: String?

    var id: String { label }
}

/// The figures each module shows, shared by the popover and the detail
/// window so both say the same thing in the same words.
enum Figures {
    // MARK: CPU

    /// The ring: system (red) and user (blue) over idle, and on Linux
    /// iowait and nice after them.
    static func cpuParts(_ reading: HostReading) -> [RingGauge.Part] {
        guard let breakdown = reading.cpuBreakdown else {
            return [.init(value: reading.cpuPercent / 100, color: StatsPalette.chart)]
        }
        var parts: [RingGauge.Part] = [
            .init(value: breakdown.system / 100, color: StatsPalette.system),
            .init(value: breakdown.user / 100, color: StatsPalette.user),
        ]
        if let ioWait = breakdown.ioWait, ioWait > 0 {
            parts.append(.init(value: ioWait / 100, color: StatsPalette.ioWait))
        }
        if let nice = breakdown.nice, nice > 0 {
            parts.append(.init(value: nice / 100, color: StatsPalette.nice))
        }
        return parts
    }

    static func cpuShares(_ reading: HostReading, full: Bool) -> [Figure] {
        var rows: [Figure] = []
        if let breakdown = reading.cpuBreakdown {
            rows.append(Figure(color: StatsPalette.system, label: "システム", value: StatsFormat.percent(breakdown.system), help: "カーネルが使った割合"))
            rows.append(Figure(color: StatsPalette.user, label: "ユーザー", value: StatsFormat.percent(breakdown.user), help: "アプリやコマンドが使った割合"))
            if full, let ioWait = breakdown.ioWait {
                rows.append(Figure(color: StatsPalette.ioWait, label: "I/O 待ち", value: StatsFormat.percent(ioWait), help: "ディスクなどの入出力を待っていた割合（Linux）"))
            }
            if full, let nice = breakdown.nice {
                rows.append(Figure(color: StatsPalette.nice, label: "nice", value: StatsFormat.percent(nice), help: "優先度を下げたプロセスが使った割合（Linux）"))
            }
        } else {
            rows.append(Figure(color: StatsPalette.chart, label: "使用率", value: StatsFormat.percent(reading.cpuPercent)))
        }
        rows.append(Figure(color: StatsPalette.idle.opacity(0.5), label: "アイドル", value: StatsFormat.percent(max(0, 100 - reading.cpuPercent))))
        return rows
    }

    /// The popover's CPU rows: the same four for every host, so they line
    /// up across the columns ("—" where a host has no value). The use of
    /// each kind of core goes under the core columns instead
    /// (`cpuKinds`), as only this Mac has it.
    static func cpuPopover(_ reading: HostReading) -> [Figure] {
        let breakdown = reading.cpuBreakdown
        return [
            Figure(color: StatsPalette.system, label: "システム", value: breakdown.map { StatsFormat.percent($0.system) } ?? "—", help: "カーネルが使った割合"),
            Figure(color: StatsPalette.user, label: "ユーザー", value: breakdown.map { StatsFormat.percent($0.user) } ?? "—", help: "アプリやコマンドが使った割合"),
            Figure(color: StatsPalette.idle.opacity(0.5), label: "アイドル", value: StatsFormat.percent(max(0, 100 - reading.cpuPercent))),
            Figure(label: "平均負荷", value: Format.load(reading.load1), help: "1分の平均負荷"),
        ]
    }

    /// The logical cores, and how many of each kind the chip has.
    static func cpuCores(_ reading: HostReading) -> [Figure] {
        var rows = reading.cores.map { [Figure(label: "論理コア", value: "\($0)")] } ?? []
        if let levels = coreLevels(reading) {
            rows.append(Figure(label: "構成", value: levels, help: "macOS の性能レベル（hw.perflevel）ごとのコア数"))
        }
        return rows
    }

    /// "8 高性能 • 4 高効率", as Stats writes the clusters; nil without
    /// performance levels (Intel, Linux).
    static func coreLevels(_ reading: HostReading) -> String? {
        guard !reading.coreLevels.isEmpty else { return nil }
        return reading.coreLevels.map { "\($0.logicalCores) \($0.kind.shortLabel)" }.joined(separator: " • ")
    }

    /// The use of each kind of core, as Stats' E-cores and P-cores rows;
    /// empty without per-core values and levels.
    static func cpuKinds(_ reading: HostReading) -> [Figure] {
        let kinds = reading.coreKinds
        guard !kinds.isEmpty else { return [] }
        return [CoreKind.efficiency, .performance, .super].compactMap { kind in
            CoreLevels.usage(of: kind, coreUsage: reading.coreUsage, kinds: kinds).map {
                Figure(color: StatsPalette.core(kind), label: kind.label, value: StatsFormat.percent($0), help: "\(kind.label)の平均使用率")
            }
        }
    }

    /// The load averages, and per core when the core count is known.
    static func load(_ reading: HostReading) -> [Figure] {
        var rows = [
            Figure(label: "1分", value: Format.load(reading.load1)),
            Figure(label: "5分", value: Format.load(reading.load5)),
            Figure(label: "15分", value: Format.load(reading.load15)),
        ]
        if let perCore = reading.loadPerCore, let cores = reading.cores {
            rows.append(Figure(label: "コアあたり（1分）", value: Format.load(perCore), help: "1分の平均を\(cores)コアで割った値。1を超えると処理が待たされています"))
        }
        return rows
    }

    // MARK: Memory

    /// The ring: the parts in use over the free memory. Linux's "available"
    /// overlaps the other parts and is not drawn.
    static func memoryParts(_ reading: HostReading) -> [RingGauge.Part] {
        let total = reading.memoryTotalBytes
        guard total > 0 else { return [] }
        guard let breakdown = reading.memoryBreakdown else {
            return [.init(value: reading.memoryUsedBytes / total, color: StatsPalette.app)]
        }
        return breakdown.parts
            .filter { ![.available, .free, .cached, .buffers].contains($0.kind) }
            .map { .init(value: $0.bytes / total, color: $0.kind.color) }
    }

    static func memorySummary(_ reading: HostReading) -> [Figure] {
        var rows = [
            Figure(label: "使用済み", value: Format.bytes(reading.memoryUsedBytes), help: "物理メモリ \(Format.bytes(reading.memoryTotalBytes)) のうち"),
            Figure(label: "空き", value: Format.bytes(max(0, reading.memoryTotalBytes - reading.memoryUsedBytes)), help: "使用済み以外（キャッシュを含む）"),
            Figure(label: "スワップ", value: Format.bytes(reading.swapUsedBytes), help: "スワップ領域 \(Format.bytes(reading.swapTotalBytes)) のうち"),
        ]
        if let pressure = reading.memoryBreakdown?.pressure {
            rows.append(Figure(label: "プレッシャー", value: pressure.label, help: "macOS のメモリプレッシャー"))
        }
        return rows
    }

    /// The popover's memory rows: the same four for every host; the
    /// pressure is macOS's and "—" elsewhere.
    static func memoryPopover(_ reading: HostReading) -> [Figure] {
        var rows = Array(memorySummary(reading).prefix(3))
        rows.append(Figure(label: "プレッシャー", value: reading.memoryBreakdown?.pressure?.label ?? "—", help: "macOS のメモリプレッシャー（ほかのホストにはありません）"))
        return rows
    }

    static func memoryParts(detail reading: HostReading) -> [Figure] {
        guard let breakdown = reading.memoryBreakdown else { return [] }
        return breakdown.parts.map { part in
            Figure(color: part.kind.color, label: part.kind.longLabel, value: Format.bytes(part.bytes))
        }
    }

    // MARK: Disk

    static func diskParts(_ disk: DiskUsage) -> [RingGauge.Part] {
        [.init(value: disk.percent / 100, color: StatsPalette.read)]
    }

    static func disk(_ disk: DiskUsage, named: Bool = true) -> [Figure] {
        [
            named ? Figure(label: "場所", value: disk.mountPoint) : Figure(label: "容量", value: Format.bytes(disk.sizeBytes)),
            Figure(label: "使用済み", value: Format.bytes(disk.usedBytes)),
            Figure(label: "空き", value: Format.bytes(disk.freeBytes)),
        ]
    }

    /// Write (red) and read (blue) now, as Stats' disk portal shows them.
    static func diskRates(_ io: DiskIO?) -> [Figure] {
        [
            Figure(color: StatsPalette.write, label: "書き込み", value: io.map { Format.rate(Int($0.writeBytesPerSecond.rounded())) } ?? "—"),
            Figure(color: StatsPalette.read, label: "読み込み", value: io.map { Format.rate(Int($0.readBytesPerSecond.rounded())) } ?? "—"),
        ]
    }

    static func diskTotals(_ io: DiskIO) -> [Figure] {
        [
            Figure(label: "書き込みの合計", value: Format.bytes(io.totalWritten), help: "起動してからすべてのディスクに書き込んだ量"),
            Figure(label: "読み込みの合計", value: Format.bytes(io.totalRead), help: "起動してからすべてのディスクから読み込んだ量"),
        ]
    }

    // MARK: Battery

    /// Stats' status: charging, charged, on hold (the adapter is in but
    /// macOS holds the charge) or discharging.
    static func batteryState(_ battery: BatteryReading) -> String {
        if battery.isCharging { return "充電中" }
        if battery.isCharged { return "充電済み" }
        return battery.onAC ? "充電を保留中" : "放電中"
    }

    static func battery(_ battery: BatteryReading, compact: Bool = false) -> [Figure] {
        var rows = [
            Figure(label: "残量", value: StatsFormat.ring(battery.level)),
            Figure(label: "状態", value: batteryState(battery)),
        ]
        if !compact {
            rows.append(Figure(label: "電源", value: battery.onAC ? "電源アダプタ" : "バッテリー"))
            let remaining = battery.minutesRemaining.map { String(format: "%d:%02d", $0 / 60, $0 % 60) }
            rows.append(Figure(label: battery.isCharging ? "充電完了まで" : "残り時間", value: remaining ?? (battery.onAC && !battery.isCharging ? "—" : "計算中")))
        }
        if let health = battery.health {
            rows.append(Figure(label: "最大容量", value: "\(health)%", help: "満充電で蓄えられる量の、設計容量に対する割合"))
        }
        if !compact, let cycles = battery.cycles {
            rows.append(Figure(label: "充放電回数", value: "\(cycles)"))
        }
        return rows
    }

    // MARK: GPU

    static func gpu(_ gpu: GPUReading, compact: Bool = false) -> [Figure] {
        var rows = [Figure(label: "モデル", value: gpu.name)]
        if let cores = gpu.coreCount {
            rows.append(Figure(label: "コア", value: "\(cores)"))
        }
        rows.append(Figure(color: StatsPalette.chart, label: "使用率", value: StatsFormat.percent(gpu.deviceUtilization), help: "GPU 全体の使用率（Device Utilization）"))
        if let used = gpu.memoryUsedBytes {
            let value: String = switch (gpu.vendor, gpu.memoryLimitBytes) {
            case let (_, limit?) where compact: "\(Format.shortBytes(used)) / \(Format.shortBytes(limit))"
            case let (.apple, limit?): "\(Format.bytes(used)) / 割り当て \(Format.bytes(limit))"
            case let (.nvidia, limit?): "\(Format.bytes(used)) / \(Format.bytes(limit))"
            default: Format.bytes(used)
            }
            rows.append(Figure(color: StatsPalette.compressed, label: "メモリ", value: value, help: gpu.vendor == .apple ? "統合メモリのうち GPU が使っている量" : "GPU のメモリ"))
        }
        return rows
    }

    /// The popover's GPU rows: cores, use and memory for every GPU, "—"
    /// where the GPU does not say.
    static func gpuPopover(_ gpu: GPUReading) -> [Figure] {
        [
            Figure(label: "コア", value: gpu.coreCount.map { "\($0)" } ?? "—"),
            Figure(color: StatsPalette.chart, label: "使用率", value: StatsFormat.percent(gpu.deviceUtilization), help: "GPU 全体の使用率（Device Utilization）"),
            Figure(
                color: StatsPalette.compressed, label: "メモリ",
                value: gpu.memoryUsedBytes.map { used in gpu.memoryLimitBytes.map { "\(Format.shortBytes(used)) / \(Format.shortBytes($0))" } ?? Format.shortBytes(used) } ?? "—",
                help: gpu.vendor == .apple ? "統合メモリのうち GPU が使っている量" : "GPU のメモリ"
            ),
        ]
    }

    // MARK: Network

    /// The interface, whether it is up and its address; latency and jitter
    /// of the rounds for a server.
    static func interface(_ reading: HostReading?, latency: LatencySummary?, isLocal: Bool) -> [Figure] {
        var rows: [Figure] = []
        let busiest = reading?.interfaces.filter(\.isPhysical).max { $0.receive + $0.transmit < $1.receive + $1.transmit }
        rows.append(Figure(label: "インターフェース", value: reading?.primaryInterface?.name ?? busiest?.device ?? "—"))
        if let address = reading?.primaryInterface?.localAddress {
            rows.append(Figure(label: "ローカル IP", value: address))
        }
        if !isLocal, let latency {
            rows.append(Figure(label: "レイテンシ", value: String(format: "%.0f ms", latency.latency * 1_000), help: "この期間のラウンドの平均往復時間（ssh のコマンドの処理を含みます）"))
            rows.append(Figure(label: "ジッター", value: latency.jitter.map { String(format: "%.0f ms", $0 * 1_000) } ?? "—", help: "連続するラウンドの往復時間の差の平均"))
        }
        return rows
    }

    static func traffic(_ reading: HostReading) -> [Figure] {
        [
            Figure(color: StatsPalette.upload, label: "送信", value: reading.transmitBytesPerSecond.map(Format.rate) ?? "—"),
            Figure(color: StatsPalette.download, label: "受信", value: reading.receiveBytesPerSecond.map(Format.rate) ?? "—"),
        ]
    }
}
