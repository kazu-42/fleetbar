import Foundation

/// The CLI's own sampling, for when the app is not running: every host at
/// once on connections of its own, a baseline round and a second one a
/// moment later for the CPU and network rates (a third if the clock did
/// not move). The rounds ask for processes, as the open popover does. It
/// repeats the app's work and costs the servers a round each, so the CLI
/// uses it only without the app.
public enum OneshotSampler {
    public static func sample(
        _ hosts: [HostEntry],
        interval: Duration = .seconds(1),
        sampler makeSampler: @escaping @Sendable (HostEntry) -> any HostSampler
    ) async -> [RoundResult] {
        await withTaskGroup(of: (Int, RoundResult).self) { group in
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
                    await sampler.shutdown()
                    return (index, result)
                }
            }
            var results = [RoundResult](repeating: .empty, count: hosts.count)
            for await (index, result) in group {
                results[index] = result
            }
            return results
        }
    }

    /// The snapshot of one sampling: a host that gave no reading is
    /// unreachable.
    public static func snapshot(_ hosts: [HostEntry], results: [RoundResult], now: Date, maxAge: Double, processes: Bool) -> FleetSnapshot {
        FleetSnapshot(
            generatedAt: now,
            appRunning: false,
            maxAgeSeconds: maxAge,
            hosts: zip(hosts, results).map { host, result in
                let reading: HostReading? = if case let .reading(reading) = result { reading } else { nil }
                return FleetSnapshot.Host(
                    entry: host,
                    reading: reading,
                    consecutiveFailures: reading == nil ? 1 : 0,
                    source: .oneshot,
                    now: now,
                    maxAge: maxAge,
                    processes: processes
                )
            }
        )
    }
}
