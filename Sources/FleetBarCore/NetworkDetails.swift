import Foundation

/// The interface a host reaches the network through, as Stats' Network
/// module shows it. No public address: that would take a third-party
/// service.
public struct PrimaryInterface: Sendable, Equatable {
    /// "en0", "ens4".
    public var name: String
    /// The interface is up and running.
    public var isUp: Bool
    /// Its IPv4 address on the local network, without the prefix length.
    public var localAddress: String?

    public init(name: String, isUp: Bool, localAddress: String? = nil) {
        self.name = name
        self.isUp = isUp
        self.localAddress = localAddress
    }

    /// A server's probe line `<interface> <address>[/<prefix>]`; nil
    /// without an interface.
    public static func parse(_ text: String) -> PrimaryInterface? {
        let fields = text.split(whereSeparator: \.isWhitespace)
        guard let name = fields.first, !name.isEmpty else { return nil }
        let address = fields.dropFirst().first.map { String($0.split(separator: "/").first ?? $0) }
        return PrimaryInterface(name: String(name), isUp: true, localAddress: address.flatMap { $0.isEmpty ? nil : $0 })
    }
}

/// How long a host's rounds took, as Stats reports a connection's latency
/// and jitter: the mean round trip, and the mean change between one round
/// trip and the next (RFC 3550's jitter without its smoothing). For a
/// server a round trip is its ssh command, so it includes the commands'
/// own time, not only the network's.
public struct LatencySummary: Sendable, Equatable {
    public var latency: Double
    public var jitter: Double?

    public init(latency: Double, jitter: Double?) {
        self.latency = latency
        self.jitter = jitter
    }

    /// Over a long range's buckets: the mean round trip of their answered
    /// rounds; no jitter, which needs the rounds one after another.
    public static func of(buckets: [HistoryBucket]) -> LatencySummary? {
        var total = 0.0
        var count = 0.0
        for bucket in buckets {
            guard let trip = bucket[.roundTrip] else { continue }
            total += Double(trip.mean) * Double(trip.count)
            count += Double(trip.count)
        }
        guard count > 0 else { return nil }
        return LatencySummary(latency: total / count, jitter: nil)
    }

    /// Over the answered rounds, oldest first; nil without any. A failed
    /// round breaks the chain, so a timeout does not count as jitter.
    public static func of(_ samples: [HistorySample]) -> LatencySummary? {
        let answered = samples.filter(\.answered).map(\.roundTrip).filter { $0.isFinite && $0 >= 0 }
        guard !answered.isEmpty else { return nil }
        var changes: [Double] = []
        var previous: Double?
        for sample in samples {
            guard sample.answered, sample.roundTrip.isFinite, sample.roundTrip >= 0 else {
                previous = nil
                continue
            }
            if let previous {
                changes.append(abs(sample.roundTrip - previous))
            }
            previous = sample.roundTrip
        }
        return LatencySummary(
            latency: answered.reduce(0, +) / Double(answered.count),
            jitter: changes.isEmpty ? nil : changes.reduce(0, +) / Double(changes.count)
        )
    }
}
