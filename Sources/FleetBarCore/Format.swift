import Foundation

/// Display strings for the popover. Fixed formats rather than the user's
/// locale, so the numbers line up and the tests can pin them.
public enum Format {
    private static let gibibyte = 1_073_741_824.0

    /// Bytes in powers of 1024: "512 B", "1.5 KiB", "10.2 GiB".
    public static func bytes(_ value: Double) -> String {
        let units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"]
        var amount = max(0, value)
        var index = 0
        while amount >= 1024, index < units.count - 1 {
            amount /= 1024
            index += 1
        }
        return index == 0 ? "\(Int(amount.rounded())) B" : String(format: "%.1f %@", amount, units[index])
    }

    /// Bytes with two or three digits, for columns: "512 KiB", "245 MiB",
    /// "1.2 GiB", "12 GiB".
    public static func shortBytes(_ value: Double) -> String {
        let units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"]
        var amount = max(0, value)
        var index = 0
        while amount >= 1024, index < units.count - 1 {
            amount /= 1024
            index += 1
        }
        if index == 0 || amount >= 9.95 {
            return "\(Int(amount.rounded())) \(units[index])"
        }
        return String(format: "%.1f %@", amount, units[index])
    }

    /// A change in bytes with its sign: "+12 MiB", "−3.4 MiB", "±0 B".
    public static func signedBytes(_ value: Double) -> String {
        if value.magnitude < 0.5 { return "±0 B" }
        return (value > 0 ? "+" : "−") + shortBytes(value.magnitude)
    }

    /// "10.2 / 16.0 GiB".
    public static func gibibytes(used: Double, total: Double) -> String {
        String(format: "%.1f / %.1f GiB", max(0, used) / gibibyte, max(0, total) / gibibyte)
    }

    /// Network throughput in powers of 1000, as Activity Monitor shows it:
    /// "0 B/s", "999 B/s", "1.2 KB/s", "12 KB/s", "3.4 MB/s".
    public static func rate(_ bytesPerSecond: Int) -> String {
        let units = ["B/s", "KB/s", "MB/s", "GB/s", "TB/s"]
        var amount = Double(max(0, bytesPerSecond))
        var index = 0
        while amount >= 999.5, index < units.count - 1 {
            amount /= 1000
            index += 1
        }
        if index == 0 || amount >= 9.95 {
            return "\(Int(amount.rounded())) \(units[index])"
        }
        return String(format: "%.1f %@", amount, units[index])
    }

    /// "23%". Rounded, never negative.
    public static func percent(_ value: Double) -> String {
        "\(Int(max(0, value).rounded()))%"
    }

    /// Load averages keep two decimals: "0.82".
    public static func load(_ value: Double) -> String {
        String(format: "%.2f", max(0, value))
    }

    /// "12分", "5時間 3分", "3日 4時間".
    public static func uptime(_ seconds: Double) -> String {
        let minutes = Int(max(0, seconds)) / 60
        let days = minutes / 1440
        let hours = minutes % 1440 / 60
        if days > 0 { return "\(days)日 \(hours)時間" }
        if hours > 0 { return "\(hours)時間 \(minutes % 60)分" }
        return "\(minutes)分"
    }

    /// Interval picker labels: "3秒", "1分", "5分".
    public static func interval(_ seconds: Int) -> String {
        seconds >= 60 && seconds % 60 == 0 ? "\(seconds / 60)分" : "\(seconds)秒"
    }

    /// Bytes as df figures, the way MachineStatus formats them: "512K",
    /// "935M", "98G", "1.8T" (powers of 1024, one decimal below ten).
    public static func dfSize(_ bytes: Double) -> String {
        let units = ["K", "M", "G", "T", "P"]
        var value = (max(0, bytes) / 1024).rounded(.down)
        var index = 0
        while value >= 1024, index < units.count - 1 {
            value /= 1024
            index += 1
        }
        if index == 0 || value >= 10 {
            return "\(Int(value.rounded()))\(units[index])"
        }
        return String(format: "%.1f%@", value, units[index])
    }

    /// Reads MachineStatus's df figures ("935M", "98G", "1.8T", powers of
    /// 1024) back into bytes.
    public static func parseDfSize(_ text: String) -> Double? {
        let scales: [Character: Double] = ["K": 1, "M": 1024, "G": 1_048_576, "T": 1_073_741_824, "P": 1_099_511_627_776]
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let unit = trimmed.last, let scale = scales[unit], let value = Double(trimmed.dropLast()) else {
            return nil
        }
        return value * scale * 1024
    }
}
