import Foundation
import IOKit

/// Apple silicon GPUs, from the `PerformanceStatistics` of their
/// IOAccelerator registry entries, as Stats reads them. This Mac asks
/// IOKit; a Mac over SSH prints the same entries with
/// `ioreg -r -d 1 -w 0 -c IOAccelerator`. Neither needs root.
public enum AppleGPU {
    /// One GPU from its registry figures.
    public static func reading(model: String?, coreCount: Int?, statistics: [String: Double]) -> GPUReading? {
        guard !statistics.isEmpty else { return nil }
        return GPUReading(
            name: model ?? "GPU",
            vendor: .apple,
            deviceUtilization: statistics["Device Utilization %"],
            rendererUtilization: statistics["Renderer Utilization %"],
            tilerUtilization: statistics["Tiler Utilization %"],
            memoryUsedBytes: statistics["In use system memory"],
            memoryLimitBytes: statistics["Alloc system memory"],
            coreCount: coreCount
        )
    }

    /// Reads ioreg's text: one GPU per `+-o` entry that has
    /// `"PerformanceStatistics" = {"key"=number,…}`.
    public static func parse(_ text: String) -> [GPUReading] {
        var gpus: [GPUReading] = []
        var model: String?
        var cores: Int?
        var statistics: [String: Double] = [:]

        func flush() {
            if let gpu = reading(model: model, coreCount: cores, statistics: statistics) {
                gpus.append(gpu)
            }
            model = nil
            cores = nil
            statistics = [:]
        }

        for rawLine in text.split(separator: "\n") {
            // Deeper registry trees indent entries with "|".
            let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: " |\t"))
            if line.hasPrefix("+-o") {
                flush()
            } else if line.hasPrefix("\"model\" = ") {
                model = quotedValue(line)
            } else if line.hasPrefix("\"gpu-core-count\" = ") {
                cores = Int(line.dropFirst("\"gpu-core-count\" = ".count))
            } else if line.hasPrefix("\"PerformanceStatistics\" = {") {
                statistics = numbers(in: line)
            }
        }
        flush()
        return gpus
    }

    /// `"model" = "Apple M5 Pro"` → `Apple M5 Pro`.
    static func quotedValue(_ line: String) -> String? {
        guard let equals = line.range(of: " = ") else { return nil }
        let value = line[equals.upperBound...].trimmingCharacters(in: .whitespaces)
        guard value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") else { return nil }
        return String(value.dropFirst().dropLast())
    }

    /// The `"key"=number` pairs of an ioreg dictionary on one line; keys
    /// whose value is not a number are skipped.
    static func numbers(in line: String) -> [String: Double] {
        guard let open = line.firstIndex(of: "{"), let close = line.lastIndex(of: "}"), open < close else { return [:] }
        var result: [String: Double] = [:]
        var rest = line[line.index(after: open) ..< close]
        while let keyStart = rest.firstIndex(of: "\"") {
            let afterQuote = rest.index(after: keyStart)
            guard let keyEnd = rest[afterQuote...].firstIndex(of: "\"") else { break }
            let key = String(rest[afterQuote ..< keyEnd])
            var value = rest[rest.index(after: keyEnd)...]
            guard value.first == "=" else {
                rest = value
                continue
            }
            value = value.dropFirst()
            let end = value.firstIndex(of: ",") ?? value.endIndex
            if let number = Double(value[..<end].trimmingCharacters(in: .whitespaces)) {
                result[key] = number
            }
            rest = value[end...]
        }
        return result
    }

    /// This Mac's GPUs straight from the IORegistry.
    public static func current() -> [GPUReading] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }
        var gpus: [GPUReading] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            let statistics = (property(entry, "PerformanceStatistics") as? [String: Any] ?? [:])
                .compactMapValues { ($0 as? NSNumber)?.doubleValue }
            let model = property(entry, "model") as? String
            let cores = (property(entry, "gpu-core-count") as? NSNumber)?.intValue
            if let gpu = reading(model: model, coreCount: cores, statistics: statistics) {
                gpus.append(gpu)
            }
        }
        return gpus
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
