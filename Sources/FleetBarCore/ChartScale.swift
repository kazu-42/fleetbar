import Foundation

/// A chart axis: a round upper bound, evenly spaced ticks and the unit the
/// labels use.
public struct ChartScale: Sendable, Equatable {
    /// In base units (bytes per second, bytes, …).
    public var upperBound: Double
    public var step: Double
    /// "KB/s"; the base units in one of it are `divisor`.
    public var unit: String
    public var divisor: Double

    public init(upperBound: Double, step: Double, unit: String, divisor: Double) {
        self.upperBound = upperBound
        self.step = step
        self.unit = unit
        self.divisor = divisor
    }

    public var ticks: [Double] {
        guard step > 0 else { return [0, upperBound] }
        return Array(stride(from: 0, through: upperBound + step / 1_000, by: step))
    }

    /// "1.5 MB/s", "0 KB/s"; without a unit just the number.
    public func label(_ value: Double) -> String {
        let amount = value / divisor
        let text = amount == amount.rounded() ? String(Int(amount.rounded())) : String(format: amount < 10 ? "%.2g" : "%.3g", amount)
        return unit.isEmpty ? text : "\(text) \(unit)"
    }

    /// The upper bound alone: "2 MB/s".
    public var upperLabel: String { label(upperBound) }

    /// An axis for network rates in powers of 1000, as Activity Monitor and
    /// `Format.rate` count them, from 1 KB/s up: the smallest of 1, 2, 5 ×
    /// 10ⁿ in the largest unit that keeps the bound below 1000, with four or
    /// five ticks.
    public static func rate(maximum: Double) -> ChartScale {
        nice(maximum: maximum, units: ["B/s", "KB/s", "MB/s", "GB/s", "TB/s"], base: 1_000, floor: 1_000)
    }

    /// An axis for memory in powers of 1024 (GiB and the like).
    public static func bytes(maximum: Double) -> ChartScale {
        nice(maximum: maximum, units: ["B", "KiB", "MiB", "GiB", "TiB"], base: 1_024, floor: 1_024)
    }

    /// A plain axis (load averages, milliseconds) from `floor` up: the
    /// smallest of 1, 2, 5 × 10ⁿ at or above `maximum`.
    public static func linear(maximum: Double, unit: String = "", floor: Double = 1) -> ChartScale {
        let value = max(maximum.isFinite ? maximum : 0, floor)
        let magnitude = pow(10, (log10(value)).rounded(.down))
        let normalized = value / magnitude
        let choice = steps.first { $0.bound >= normalized - 1e-9 } ?? (10, 2.5)
        return ChartScale(upperBound: choice.bound * magnitude, step: choice.step * magnitude, unit: unit, divisor: 1)
    }

    /// Steps of the 1-2-5 series and how many ticks each splits into.
    private static let steps: [(bound: Double, step: Double)] = [
        (1, 0.25), (2, 0.5), (5, 1), (10, 2.5), (20, 5), (50, 10), (100, 25), (200, 50), (500, 100),
    ]

    private static func nice(maximum: Double, units: [String], base: Double, floor: Double) -> ChartScale {
        let value = max(maximum.isFinite ? maximum : 0, floor)
        var index = 0
        var divisor = 1.0
        while value / divisor >= base, index < units.count - 1 {
            divisor *= base
            index += 1
        }
        let amount = value / divisor
        guard let choice = steps.first(where: { $0.bound >= amount }) else {
            // Past 500 of a unit: one of the next.
            let next = min(index + 1, units.count - 1)
            let nextDivisor = next == index ? divisor : divisor * base
            return ChartScale(upperBound: nextDivisor, step: nextDivisor / 4, unit: units[next], divisor: nextDivisor)
        }
        return ChartScale(upperBound: choice.bound * divisor, step: choice.step * divisor, unit: units[index], divisor: divisor)
    }
}
