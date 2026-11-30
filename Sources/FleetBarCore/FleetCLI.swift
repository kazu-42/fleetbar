import Foundation

/// `fleetbar status`'s options.
public struct StatusOptions: Sendable, Equatable {
    public var json = false
    /// Names or ssh destinations; empty for every host.
    public var hosts: [String] = []
    public var processes = false
    public var refresh = false
    public var maxAge = FleetSnapshot.defaultMaxAge

    public init(json: Bool = false, hosts: [String] = [], processes: Bool = false, refresh: Bool = false, maxAge: Double = FleetSnapshot.defaultMaxAge) {
        self.json = json
        self.hosts = hosts
        self.processes = processes
        self.refresh = refresh
        self.maxAge = maxAge
    }
}

/// `fleetbar pick`'s options.
public struct PickOptions: Sendable, Equatable {
    public var json = false
    public var requirements = PlacementRequirements()
    public var refresh = false
    public var maxAge = FleetSnapshot.defaultMaxAge

    public init(json: Bool = false, requirements: PlacementRequirements = PlacementRequirements(), refresh: Bool = false, maxAge: Double = FleetSnapshot.defaultMaxAge) {
        self.json = json
        self.requirements = requirements
        self.refresh = refresh
        self.maxAge = maxAge
    }
}

/// What one CLI call prints and returns. An `Error` too, so a call that
/// cannot answer hands its output up as a failure.
public struct CLIOutput: Error, Sendable, Equatable {
    public var stdout: String
    public var stderr: String
    public var status: Int32

    public init(stdout: String = "", stderr: String = "", status: Int32) {
        self.stdout = stdout
        self.stderr = stderr
        self.status = status
    }
}

/// `fleetbar status` and `fleetbar pick`: the running app's snapshot over
/// its socket, or, when the app is not running, one sampling of the CLI's
/// own (marked `oneshot`).
///
/// Exit status: 0 when it answered (for `pick`, when a host fits), 3 when
/// no host fits, 2 for a usage error (an unknown host among the names),
/// 1 when there is no snapshot at all.
public enum FleetCLI {
    public struct Context: Sendable {
        public var socketPath: String
        /// The hosts of hosts.json, to name the known ones.
        public var hosts: @Sendable () throws -> [HostEntry]
        /// One sampling of the named hosts (nil for all), for when the app
        /// does not answer.
        public var oneshot: @Sendable (_ hosts: [HostEntry], _ processes: Bool, _ maxAge: Double) async -> FleetSnapshot
        /// How long to wait for a snapshot, and for a refresh on top of
        /// the app's own limit.
        public var snapshotTimeout: Double = 3

        public init(
            socketPath: String = SnapshotSocket.defaultPath,
            hosts: @escaping @Sendable () throws -> [HostEntry],
            oneshot: @escaping @Sendable (_ hosts: [HostEntry], _ processes: Bool, _ maxAge: Double) async -> FleetSnapshot
        ) {
            self.socketPath = socketPath
            self.hosts = hosts
            self.oneshot = oneshot
        }
    }

    public static let exitNoFit: Int32 = 3
    public static let exitUsage: Int32 = 2

    public static func status(_ options: StatusOptions, context: Context) async -> CLIOutput {
        let result = await snapshot(names: options.hosts, processes: options.processes, refresh: options.refresh, maxAge: options.maxAge, context: context)
        guard case let .success((snapshot, note)) = result else {
            if case let .failure(output) = result { return output }
            return CLIOutput(status: 1)
        }
        if options.json {
            return CLIOutput(stdout: encode(snapshot), stderr: note.map { $0 + "\n" } ?? "", status: 0)
        }
        var text = table(snapshot)
        if options.processes {
            text += processTables(snapshot)
        }
        text += footer(snapshot)
        return CLIOutput(stdout: text, stderr: note.map { $0 + "\n" } ?? "", status: 0)
    }

    public static func pick(_ options: PickOptions, context: Context) async -> CLIOutput {
        let names = options.requirements.only + options.requirements.exclude
        if let unknown = unknownNames(names, context: context) { return unknown }
        let result = await snapshot(names: [], processes: false, refresh: options.refresh, maxAge: options.maxAge, context: context)
        guard case let .success((snapshot, note)) = result else {
            if case let .failure(output) = result { return output }
            return CLIOutput(status: 1)
        }
        let placement = Placement.pick(snapshot, options.requirements)
        let status: Int32 = placement.pick == nil ? exitNoFit : 0
        let stderr = note.map { $0 + "\n" } ?? ""
        if options.json {
            return CLIOutput(stdout: encode(placement), stderr: stderr, status: status)
        }
        return CLIOutput(stdout: describe(placement) + footer(snapshot), stderr: stderr, status: status)
    }

    // MARK: - The snapshot

    /// The app's snapshot (after a refresh when asked, or when processes
    /// are, which the app keeps only while the popover is open), else one
    /// sampling of the CLI's own with a note why.
    static func snapshot(names: [String], processes: Bool, refresh: Bool, maxAge: Double, context: Context) async -> Result<(FleetSnapshot, String?), CLIOutput> {
        if let unknown = unknownNames(names, context: context) { return .failure(unknown) }
        let refreshing = refresh || processes
        let request = SnapshotRequest(
            request: refreshing ? .refresh : .snapshot,
            hosts: names.isEmpty ? nil : names,
            processes: processes ? true : nil,
            // --refresh samples every named host now (within the app's
            // limit of one round every few seconds per host).
            maxAge: refresh ? 0 : maxAge,
            timeout: refreshing ? SnapshotRequest.defaultTimeout : nil
        )
        let timeout = context.snapshotTimeout + (refreshing ? SnapshotRequest.defaultTimeout : 0)
        var note: String?
        switch SnapshotClient.send(request, to: context.socketPath, timeout: timeout) {
        case let .success(data):
            if var snapshot = try? FleetSnapshot.decoder.decode(FleetSnapshot.self, from: data) {
                // The request's age decided what to sample; staleness is
                // judged against the caller's --max-age.
                snapshot = restaled(snapshot, maxAge: maxAge)
                return .success((snapshot, nil))
            }
            if let failure = try? FleetSnapshot.decoder.decode(SnapshotFailure.self, from: data) {
                return .failure(CLIOutput(stderr: "fleetbar: the app refused the request: \(failure.error)\n", status: 1))
            }
            note = "fleetbar: the app's answer could not be read; sampled every host once instead"
        case .failure(.notRunning):
            note = "fleetbar: FleetBar is not running; sampled every host once (source oneshot)"
        case .failure(.timedOut):
            note = "fleetbar: FleetBar did not answer within \(Int(timeout)) s; sampled every host once instead"
        case let .failure(.failed(reason)):
            note = "fleetbar: could not reach FleetBar (\(reason)); sampled every host once instead"
        }
        let hosts: [HostEntry]
        do {
            hosts = try context.hosts()
        } catch {
            return .failure(CLIOutput(stderr: "fleetbar: hosts.json: \(error)\n", status: 1))
        }
        let chosen = names.isEmpty ? hosts : hosts.filter { host in names.contains { $0 == host.name || $0 == host.ssh } }
        return .success((await context.oneshot(chosen, processes, maxAge), note))
    }

    /// A usage error for names that are no host of hosts.json, or nil.
    static func unknownNames(_ names: [String], context: Context) -> CLIOutput? {
        guard !names.isEmpty, let hosts = try? context.hosts() else { return nil }
        let unknown = names.filter { name in !hosts.contains { $0.name == name || $0.ssh == name } }
        guard !unknown.isEmpty else { return nil }
        let known = hosts.map(\.name).joined(separator: ", ")
        return CLIOutput(stderr: "fleetbar: no host named \(unknown.map { "\"\($0)\"" }.joined(separator: ", ")) (hosts: \(known))\n", status: exitUsage)
    }

    static func restaled(_ snapshot: FleetSnapshot, maxAge: Double) -> FleetSnapshot {
        var snapshot = snapshot
        snapshot.maxAgeSeconds = maxAge
        for index in snapshot.hosts.indices {
            let host = snapshot.hosts[index]
            snapshot.hosts[index].stale = host.sampledAt == nil || (host.ageSeconds ?? .infinity) > maxAge
        }
        return snapshot
    }

    static func encode(_ value: some Encodable) -> String {
        let data = (try? FleetSnapshot.encoder(pretty: true).encode(value)) ?? Data()
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    // MARK: - Text

    /// ok, busy, stale, unreachable or never answered.
    static func state(_ host: FleetSnapshot.Host) -> String {
        if host.sampledAt == nil { return host.consecutiveFailures > 0 ? "unreachable" : "no data yet" }
        if !host.reachable { return "unreachable" }
        if host.stale { return "stale" }
        return host.headroom?.busy == true ? "busy" : "ok"
    }

    static func age(_ seconds: Double?) -> String {
        guard let seconds else { return "-" }
        if seconds < 120 { return "\(Int(seconds.rounded()))s" }
        if seconds < 7200 { return "\(Int((seconds / 60).rounded()))m" }
        return "\(Int((seconds / 3600).rounded()))h"
    }

    static func table(_ snapshot: FleetSnapshot) -> String {
        var rows = [["HOST", "KIND", "SOURCE", "AGE", "CPU", "LOAD 1m/5m", "CORES", "FREE", "MEM AVAIL/TOTAL", "DISK FREE", "STATE"]]
        for host in snapshot.hosts {
            let disk = host.disks?.max(by: { $0.freeBytes < $1.freeBytes })
            rows.append([
                host.name,
                host.kind?.rawValue ?? "-",
                host.source.rawValue,
                age(host.ageSeconds),
                host.cpu.map { "\(Int($0.percent.rounded()))%" } ?? "-",
                host.load.map { String(format: "%.2f/%.2f", $0.one, $0.five) } ?? "-",
                host.cores.map { String($0.logical) } ?? "-",
                host.headroom?.freeCores.map { String(format: "%.1f", $0) } ?? "-",
                host.memory.map { "\(Format.bytes(Double($0.availableBytes)))/\(Format.bytes(Double($0.totalBytes)))" } ?? "-",
                disk.map { Format.bytes(Double($0.freeBytes)) } ?? "-",
                state(host),
            ])
        }
        return columns(rows, rightAligned: [4, 5, 6, 7, 8, 9])
    }

    static func processTables(_ snapshot: FleetSnapshot) -> String {
        var text = ""
        for host in snapshot.hosts {
            guard let processes = host.processes else { continue }
            let scope = host.processScope == .user ? "this user's processes" : "all users"
            text += "\n\(host.name) (\(scope))\n"
            if processes.isEmpty {
                text += "  none listed\n"
                continue
            }
            var rows = [["PID", "USER", "CPU%", "RSS", "NAME"]]
            for process in processes.prefix(10) {
                rows.append([String(process.pid), process.user, String(format: "%.1f", process.cpuPercent), process.rssBytes.map { Format.shortBytes(Double($0)) } ?? "-", process.name])
            }
            text += columns(rows, rightAligned: [0, 2, 3], indent: "  ")
        }
        return text
    }

    static func footer(_ snapshot: FleetSnapshot) -> String {
        let source = snapshot.appRunning ? "the running app's snapshot" : "one sampling of its own (the app is not running)"
        return "\nfrom \(source); stale after \(Int(snapshot.maxAgeSeconds)) s\n"
    }

    /// The pick and why, the others with their headroom, and the hosts not
    /// considered.
    static func describe(_ placement: PlacementResult) -> String {
        var text = ""
        let fitting = placement.hosts.filter(\.fits)
        let short = placement.hosts.filter { $0.considered && !$0.fits }
        let skipped = placement.hosts.filter { !$0.considered }
        if let best = fitting.first {
            text += "pick: \(best.name)\(best.ssh.map { " (ssh \($0))" } ?? " (this Mac)")\n"
            text += "  \(headroom(best))\n"
        } else {
            text += "no host fits\(requirements(placement.requirements))\n"
        }
        let others = fitting.dropFirst().map { ($0, "") } + short.map { ($0, "does not fit: " + shortfall($0, placement.requirements)) }
        if !others.isEmpty {
            text += "others:\n"
            for (candidate, note) in others {
                text += "  \(candidate.name): \(headroom(candidate))\(note.isEmpty ? "" : " — " + note)\n"
            }
        }
        if !skipped.isEmpty {
            text += "not considered:\n"
            for candidate in skipped {
                text += "  \(candidate.name): \(candidate.reasons.map(reason).joined(separator: ", "))\n"
            }
        }
        return text
    }

    static func headroom(_ candidate: PlacementResult.Candidate) -> String {
        var parts: [String] = []
        if let free = candidate.headroom?.freeCores, let logical = candidate.logicalCores {
            parts.append(String(format: "%.1f free cores of %d", free, logical) + (candidate.loadFive.map { String(format: " (5-min load %.2f)", $0) } ?? ""))
        }
        if let memory = candidate.headroom?.availableMemoryBytes {
            parts.append("\(Format.bytes(Double(memory))) memory available")
        }
        if let disk = candidate.maxDiskFreeBytes {
            parts.append("\(Format.bytes(Double(disk))) free on \(candidate.maxDiskMount ?? "a disk")")
        }
        if candidate.headroom?.busy == true { parts.append("busy") }
        return parts.joined(separator: ", ")
    }

    static func requirements(_ requirements: PlacementRequirements) -> String {
        var parts: [String] = []
        if let cores = requirements.cores { parts.append(String(format: "%g free cores", cores)) }
        if let memory = requirements.memoryBytes { parts.append("\(Format.bytes(Double(memory))) memory") }
        if let disk = requirements.diskBytes { parts.append("\(Format.bytes(Double(disk))) disk") }
        return parts.isEmpty ? "" : " with " + parts.joined(separator: ", ")
    }

    static func shortfall(_ candidate: PlacementResult.Candidate, _ requirements: PlacementRequirements) -> String {
        candidate.reasons.map { reason -> String in
            switch reason {
            case .cores: String(format: "needs %g free cores", requirements.cores ?? 0)
            case .memory: "needs \(Format.bytes(Double(requirements.memoryBytes ?? 0))) memory"
            case .disk: "needs \(Format.bytes(Double(requirements.diskBytes ?? 0))) free on a disk"
            default: Self.reason(reason)
            }
        }.joined(separator: ", ")
    }

    static func reason(_ reason: PlacementResult.Reason) -> String {
        switch reason {
        case .excluded: "excluded"
        case .notListed: "not in --only"
        case .unreachable: "unreachable"
        case .stale: "stale (use --refresh or a larger --max-age)"
        case .cores: "too few free cores"
        case .memory: "too little available memory"
        case .disk: "too little free disk"
        }
    }

    /// Columns padded to their widest cell, two spaces apart.
    static func columns(_ rows: [[String]], rightAligned: Set<Int>, indent: String = "") -> String {
        let count = rows.map(\.count).max() ?? 0
        let widths = (0 ..< count).map { column in rows.map { column < $0.count ? $0[column].count : 0 }.max() ?? 0 }
        return rows.map { row in
            indent + row.enumerated().map { index, cell in
                let padding = String(repeating: " ", count: max(0, widths[index] - cell.count))
                if index == row.count - 1, !rightAligned.contains(index) { return cell }
                return rightAligned.contains(index) ? padding + cell : cell + padding
            }.joined(separator: "  ")
        }.joined(separator: "\n") + "\n"
    }
}
