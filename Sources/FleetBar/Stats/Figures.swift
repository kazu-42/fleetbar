import FleetBarCore
import SwiftUI

/// The modules of the popover's columns and of the detail window.
enum StatsModule: String, CaseIterable, Identifiable, Hashable {
    case cpu
    case gpu
    case memory
    case disk
    case network
    case battery

    var id: String { rawValue }

    var label: String {
        switch self {
        case .cpu: "CPU"
        case .gpu: "GPU"
        case .memory: "メモリ"
        case .disk: "ディスク"
        case .network: "ネットワーク"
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

    /// The logical cores, and of each kind when the chip has kinds.
    static func cpuCores(_ reading: HostReading) -> [Figure] {
        reading.cores.map { [Figure(label: "論理コア", value: "\($0)")] } ?? []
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

    // MARK: Network

    static func traffic(_ reading: HostReading) -> [Figure] {
        [
            Figure(color: StatsPalette.upload, label: "送信", value: reading.transmitBytesPerSecond.map(Format.rate) ?? "—"),
            Figure(color: StatsPalette.download, label: "受信", value: reading.receiveBytesPerSecond.map(Format.rate) ?? "—"),
        ]
    }
}

extension HostReading {
    /// The kind of each logical core; none known yet.
    var coreKinds: [CoreKind] { [] }
}
