import Foundation

/// One host in `FleetBar --json`, the snapshot agents read to decide where
/// to place work. Fields a host could not report are left out.
public struct HostSummary: Codable, Sendable, Equatable {
    public var name: String
    public var reachable: Bool
    public var hostname: String?
    public var release: String?
    public var kernel: String?
    public var uptimeSeconds: Int?
    /// Whole-machine CPU use over the sampling second, 0-100.
    public var cpuPercent: Double?
    public var cores: Int?
    public var load1: Double?
    public var load5: Double?
    public var load15: Double?
    public var memoryUsedBytes: Int64?
    public var memoryTotalBytes: Int64?
    public var disks: [Disk]?
    /// Summed over physical interfaces.
    public var rxBytesPerSecond: Int?
    public var txBytesPerSecond: Int?

    public struct Disk: Codable, Sendable, Equatable {
        public var mountPoint: String
        public var usedPercent: Double
        /// Exact for this Mac; for a remote host parsed from df's rounded
        /// figures, two or three significant digits.
        public var sizeBytes: Int64
        public var usedBytes: Int64
        public var availableBytes: Int64
    }

    public init(name: String, result: RoundResult) {
        self.name = name
        guard case let .reading(reading) = result else {
            reachable = false
            return
        }
        reachable = true
        hostname = reading.hostname.isEmpty ? nil : reading.hostname
        release = reading.release.isEmpty ? nil : reading.release
        kernel = reading.kernel
        uptimeSeconds = Int(reading.uptimeSeconds)
        cpuPercent = (reading.cpuPercent * 10).rounded() / 10
        cores = reading.cores
        load1 = reading.load1
        load5 = reading.load5
        load15 = reading.load15
        memoryUsedBytes = Int64(reading.memoryUsedBytes.rounded())
        memoryTotalBytes = Int64(reading.memoryTotalBytes.rounded())
        disks = reading.disks.map { disk in
            Disk(
                mountPoint: disk.mountPoint,
                usedPercent: disk.percent,
                sizeBytes: Int64(disk.sizeBytes.rounded()),
                usedBytes: Int64(disk.usedBytes.rounded()),
                availableBytes: Int64(disk.freeBytes.rounded())
            )
        }
        rxBytesPerSecond = reading.receiveBytesPerSecond
        txBytesPerSecond = reading.transmitBytesPerSecond
    }

    /// Samples every host at once: a baseline round, a second one a moment
    /// later for the CPU and network rates (a third if the clock did not
    /// move), in the order of `hosts`. The rounds ask for processes, as the
    /// open popover does.
    public static func sample(
        _ hosts: [HostEntry],
        interval: Duration = .seconds(1),
        sampler makeSampler: @escaping @Sendable (HostEntry) -> any HostSampler
    ) async -> [HostSummary] {
        await withTaskGroup(of: (Int, HostSummary).self) { group in
            for (index, host) in hosts.enumerated() {
                group.addTask {
                    let sampler = makeSampler(host)
                    let request = RoundRequest(processes: true)
                    var result = await sampler.sample(request)
                    var rounds = 1
                    while result == .baseline, rounds < 3 {
                        try? await Task.sleep(for: interval)
                        result = await sampler.sample(request)
                        rounds += 1
                    }
                    return (index, HostSummary(name: host.name, result: result))
                }
            }
            var summaries = [HostSummary?](repeating: nil, count: hosts.count)
            for await (index, summary) in group {
                summaries[index] = summary
            }
            return summaries.compactMap(\.self)
        }
    }

    public static func encode(_ summaries: [HostSummary]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(summaries) + Data("\n".utf8)
    }
}
