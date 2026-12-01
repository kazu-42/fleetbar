@testable import FleetBarAgentKit
import Foundation
import Testing

/// A server's recorder: counters to averages, its buffer and files, its
/// socket, the history request, and the service FleetBar installs.
@Suite(.serialized) struct RecorderTests {
    /// 2026-12-01 12:00:00 UTC, a whole ten minutes.
    static let noon = Date(timeIntervalSince1970: 1_796_126_400)

    static func close(_ stat: SeriesStat?, _ value: Double, tolerance: Double = 0.001) -> Bool {
        guard let stat else { return false }
        return abs(Double(stat.mean) - value) <= tolerance * max(1, abs(value)) && stat.min == stat.mean && stat.max == stat.mean && stat.count == 1
    }

    // MARK: Counters to averages

    @Test func countersGiveTheIntervalsExactAverageAndTheMomentItsValues() throws {
        let system = FakeLinux()
        system.set(step: 0)
        var recorder = HistoryRecorder()
        // The first reading is the baseline.
        let baseline = recorder.record(.linux(system, now: Self.noon.addingTimeInterval(5)))
        #expect(baseline == nil)
        system.set(step: 10)
        let recorded = recorder.record(.linux(system, now: Self.noon.addingTimeInterval(605)))
        let bucket = try #require(recorded)
        // The interval's middle, 12:05, is in the 12:00 bucket.
        #expect(bucket.start == Self.noon)
        #expect(bucket.tier == .tenMinutes)
        #expect(bucket.source == .recorder)
        #expect(bucket.rounds == 1 && bucket.answered == 1)
        // 1,000 user and 500 system ticks of 10,000 (softirq unchanged).
        #expect(Self.close(bucket[.cpu], 15))
        #expect(Self.close(bucket[.cpuUser], 10))
        #expect(Self.close(bucket[.cpuSystem], 5))
        #expect(Self.close(bucket[.cpuIOWait], 0))
        // ens4 only (lo and docker0 are virtual): 300,000 and 30,000 bytes.
        #expect(Self.close(bucket[.receive], 500))
        #expect(Self.close(bucket[.transmit], 50))
        // The whole disk only: 600 and 1,200 sectors of 512 bytes.
        #expect(Self.close(bucket[.diskRead], 512))
        #expect(Self.close(bucket[.diskWrite], 1_024))
        // The moment's values.
        #expect(Self.close(bucket[.load1], 0.5))
        #expect(Self.close(bucket[.load15], 0.3))
        #expect(Self.close(bucket[.memoryUsed], 2_000_000 * 1024))
        #expect(Self.close(bucket[.memoryTotal], 8_000_000 * 1024))
        #expect(Self.close(bucket[.swapUsed], 500_000 * 1024))
        #expect(Self.close(bucket[.roundSpacing], 600))
        // No process lists, no round trips.
        #expect(bucket[.roundTrip] == nil)
        #expect(bucket[.gpu] == nil)
    }

    @Test func aMacs32BitTicksWrapAndABootOrAResetCounterTellsNothing() throws {
        let top = UInt64(UInt32.max)
        func sample(_ seconds: Double, user: UInt64, idle: UInt64, boot: Int64 = 1_700_000_000, received: UInt64 = 1_000) -> RecorderSample {
            RecorderSample(
                date: Self.noon.addingTimeInterval(seconds),
                bootTime: boot,
                cpu: RecorderCPUTicks(user: user, nice: 0, system: 0, idle: idle, bits: 32),
                interfaces: ["en0": RecorderCounter(inbound: received, outbound: 0)],
                load: [1, 2, 3],
                memoryUsed: 4e9
            )
        }
        var recorder = HistoryRecorder()
        _ = recorder.record(sample(0, user: top - 99, idle: top - 299))
        // Both wrapped: 200 user and 600 idle ticks.
        let afterWrap = recorder.record(sample(600, user: 100, idle: 300))
        let wrapped = try #require(afterWrap)
        #expect(Self.close(wrapped[.cpu], 25))
        // A 64-bit counter that went back started again: no network rate.
        let afterReset = recorder.record(sample(1_200, user: 300, idle: 900, received: 10))
        let reset = try #require(afterReset)
        #expect(reset[.receive] == nil)
        #expect(Self.close(reset[.cpu], 25))
        // After a boot every counter starts again: only the moment's values.
        let afterBoot = recorder.record(sample(1_800, user: 5, idle: 20, boot: 1_700_500_000))
        let booted = try #require(afterBoot)
        #expect(booted[.cpu] == nil)
        #expect(booted[.receive] == nil)
        #expect(Self.close(booted[.load1], 1))
        #expect(Self.close(booted[.memoryUsed], 4e9))
        // A wrap is not taken for a 64-bit reset, nor the other way round.
        #expect(HistoryRecorder.growth(from: top - 9, to: 10, bits: 32) == 20)
        #expect(HistoryRecorder.growth(from: 500, to: 10, bits: 64) == nil)
        #expect(HistoryRecorder.growth(from: 10, to: 500, bits: 64) == 490)
    }

    @Test func anIntervalTooLongOrGoingBackGivesNoBucket() {
        var recorder = HistoryRecorder()
        let sample = { (seconds: Double) in RecorderSample(date: Self.noon.addingTimeInterval(seconds), load: [1, 1, 1]) }
        _ = recorder.record(sample(0))
        // The host was suspended for an hour.
        let suspended = recorder.record(sample(3_600))
        #expect(suspended == nil)
        let next = recorder.record(sample(4_200))
        #expect(next != nil)
        // The clock was set back.
        let back = recorder.record(sample(4_000))
        #expect(back == nil)
    }

    // MARK: The buffer and the files

    static func bucket(_ minute: Double, cpu: Double) -> HistoryBucket {
        var bucket = HistoryBucket(start: noon.addingTimeInterval(minute * 60), tier: .tenMinutes, source: .recorder)
        bucket.add(answered: true, values: [(.cpu, cpu)])
        return bucket
    }

    @Test func theBufferIsWrittenOnceAnHourAndHoldsOneBucketsReadingsAsOne() {
        var buffer = RecorderBuffer()
        for minute in stride(from: 0.0, to: 50, by: 10) {
            let over = buffer.add(Self.bucket(minute, cpu: 10))
            #expect(!over)
        }
        // 12:50-13:00 ends on the hour.
        let hour = buffer.add(Self.bucket(50, cpu: 10))
        #expect(hour)
        let written = buffer.take()
        #expect(written.count == 6)
        #expect(buffer.pending.isEmpty)
        #expect(buffer.newest == Self.noon.addingTimeInterval(3_000))
        // A test's short interval: readings of one bucket are one bucket.
        let first = buffer.add(Self.bucket(60, cpu: 10))
        let second = buffer.add(Self.bucket(60, cpu: 30))
        #expect(!first && !second)
        #expect(buffer.pending.count == 1)
        #expect(buffer.pending.first?[.cpu]?.mean == 20)
        // A write that failed puts its buckets back ahead of newer ones.
        let failed = buffer.take()
        let newer = buffer.add(Self.bucket(70, cpu: 1))
        #expect(!newer)
        buffer.restore(failed)
        #expect(buffer.pending.map(\.start) == [Self.noon.addingTimeInterval(3_600), Self.noon.addingTimeInterval(4_200)])
        // A bucket in the next hour after a missed one: an hour is over too.
        var late = RecorderBuffer()
        let before = late.add(Self.bucket(30, cpu: 1))
        let after = late.add(Self.bucket(70, cpu: 1))
        #expect(!before && after)
    }

    @Test func filesKeepAboutEightDays() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "fleetbar-recorder-files-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let files = HistoryFiles(directory: directory)
        for day in 0 ..< 12 {
            try files.append([Self.bucket(Double(day) * 1_440, cpu: 1)]) { _ in RecorderService.retention }
        }
        let days = files.files(of: .tenMinutes).map(\.day)
        #expect(days.count == 9)
        #expect(days.first == HistoryFiles.day(of: Self.noon.addingTimeInterval(3 * 86_400)))
        let mode = try FileManager.default.attributesOfItem(atPath: directory + "/" + files.files(of: .tenMinutes)[0].name)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    // MARK: The service and its socket

    /// A short folder: a socket's path has to fit in 104 bytes.
    static func folder() -> String {
        "/tmp/fbrec-" + UUID().uuidString.prefix(8)
    }

    @Test func theServiceWritesWhenAskedAndBeforeItStops() throws {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let readings = Locked(0)
        let service = RecorderService(
            interval: 600,
            directory: directory + "/history",
            socketPath: directory + "/recorder.sock",
            log: { _ in }
        ) {
            let step = readings.withLock { count -> Int in
                count += 1
                return count
            }
            return RecorderSample(date: Self.noon.addingTimeInterval(Double(step) * 600 + 5), load: [Double(step), 1, 1])
        }
        try service.start(handlesSignals: false)
        defer { service.stop() }
        let files = HistoryFiles(directory: directory + "/history")
        let socket = directory + "/recorder.sock"
        // The baseline, then a reading: one bucket waits in memory.
        service.tickNow()
        #expect(RecorderClient.ask(.status, path: socket)?.pending == 1)
        #expect(files.read(.tenMinutes, since: .distantPast).isEmpty)
        // FleetBar connects: the stream asks for the buckets to be written.
        let status = try #require(RecorderClient.ask(.flush, path: socket))
        #expect(status.pending == 0)
        #expect(status.version == AgentProtocol.version)
        #expect(status.interval == 600)
        #expect(status.newest == Int64(Self.noon.addingTimeInterval(600).timeIntervalSince1970))
        #expect(files.read(.tenMinutes, since: .distantPast).map(\.source) == [.recorder])
        // SIGTERM: what waits is written before the exit, and the socket goes.
        service.tickNow()
        service.flushForExit()
        #expect(files.read(.tenMinutes, since: .distantPast).count == 2)
        #expect(!FileManager.default.fileExists(atPath: socket))
        #expect(RecorderClient.ask(.status, path: socket) == nil)
    }

    @Test func sigtermWritesWhatWaitsBeforeTheProcessEnds() async throws {
        let directory = Self.folder()
        defer {
            try? FileManager.default.removeItem(atPath: directory)
            signal(SIGTERM, SIG_DFL)
            signal(SIGINT, SIG_DFL)
        }
        let quitCode = Locked<Int32?>(nil)
        let readings = Locked(0)
        let service = RecorderService(
            interval: 600,
            directory: directory + "/history",
            socketPath: directory + "/recorder.sock",
            log: { _ in },
            quit: { code in quitCode.withLock { $0 = code } }
        ) {
            let step = readings.withLock { count -> Int in
                count += 1
                return count
            }
            return RecorderSample(date: Self.noon.addingTimeInterval(Double(step) * 600 + 5), load: [Double(step), 1, 1])
        }
        try service.start()
        defer { service.stop() }
        service.tickNow()
        // The service manager stops it: the signal arrives on the
        // recorder's own queue (a sync onto it there would trap).
        kill(getpid(), SIGTERM)
        let deadline = Date().addingTimeInterval(5)
        while quitCode.withLock({ $0 }) == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(quitCode.withLock { $0 } == 0)
        #expect(HistoryFiles(directory: directory + "/history").read(.tenMinutes, since: .distantPast).count == 1)
        #expect(!FileManager.default.fileExists(atPath: directory + "/recorder.sock"))
    }

    @Test func aSecondRecorderIsRefusedAndANonCommandGetsNoAnswer() throws {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let make = {
            RecorderService(interval: 600, directory: directory + "/history", socketPath: directory + "/recorder.sock", log: { _ in }) {
                RecorderSample(date: Date(), load: [1, 1, 1])
            }
        }
        let first = make()
        try first.start(handlesSignals: false)
        defer { first.stop() }
        #expect(throws: SnapshotServerError.inUse) { try make().start(handlesSignals: false) }
        // Only `flush` and `status` are commands.
        let address = try #require(SnapshotSocket.address(directory + "/recorder.sock"))
        let descriptor = SnapshotSocket.makeSocket()
        defer { Foundation.close(descriptor) }
        SnapshotSocket.setTimeout(descriptor, 2)
        #expect(SnapshotSocket.connect(descriptor, to: address) == 0)
        #expect(SnapshotSocket.writeAll(descriptor, Data("rm -rf /\n".utf8)))
        var buffer = [UInt8](repeating: 0, count: 64)
        #expect(SnapshotSocket.read(descriptor, into: &buffer) <= 0)
    }

    @Test func theTestIntervalIsBoundedAndOtherwiseTenMinutes() {
        #expect(RecorderService.interval(environment: [:]) == 600)
        #expect(RecorderService.interval(environment: ["FLEETBAR_RECORDER_INTERVAL": "60"]) == 60)
        #expect(RecorderService.interval(environment: ["FLEETBAR_RECORDER_INTERVAL": "1"]) == 600)
        #expect(RecorderService.interval(environment: ["FLEETBAR_RECORDER_INTERVAL": "86400"]) == 600)
        #expect(RecorderService.interval(environment: ["FLEETBAR_RECORDER_INTERVAL": "ten"]) == 600)
    }

    // MARK: The history request

    @Test func aHistoryRequestIsAFixedLine() throws {
        let request = AgentHistoryRequest(id: 12, since: 1_796_126_400)
        #expect(request.line == "history 12 since=1796126400")
        #expect(try AgentHistoryRequest.parse(Array(request.line.utf8)) == request)
        for bad in ["history 012 since=1", "history 1 since=01", "history 1 since=1 x", "history 1", "history 1 since=", "history 1 since=-5", "history 1234567890 since=1", "history 1 since=1234567890123", "history  1 since=1", "history 1 until=1"] {
            #expect(throws: AgentProtocolError.self) { try AgentHistoryRequest.parse(Array(bad.utf8)) }
        }
    }

    @Test func theAnswerHoldsOnlyTheRecordersBucketsOfTheLastEightDays() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "fleetbar-recorder-answer-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let files = HistoryFiles(directory: directory)
        let now = Self.noon.addingTimeInterval(9 * 86_400)
        var buckets: [HistoryBucket] = []
        for index in 0 ..< 9 * 144 {
            buckets.append(Self.bucket(Double(index) * 10, cpu: 5))
        }
        try files.append(buckets) { _ in 30 * 86_400 }
        // A line of FleetBar's own in the folder is not the recorder's.
        var own = HistoryBucket(start: now, tier: .tenMinutes)
        own.add(answered: true, values: [(.cpu, 99)])
        try files.append([own]) { _ in 30 * 86_400 }
        let answer = AgentHistory.read(directory: directory, since: .distantPast, now: now, recorder: nil)
        #expect(answer.lines.count == 8 * 144)
        let taken = answer.buckets(since: .distantPast, now: now)
        #expect(taken.count == 8 * 144)
        #expect(taken.allSatisfy { $0.source == .recorder && $0[.cpu]?.mean == 5 })
        #expect(taken.first?.start == now.addingTimeInterval(-8 * 86_400))
        // From a point on.
        let recent = AgentHistory.read(directory: directory, since: now.addingTimeInterval(-3_600), now: now, recorder: nil)
        #expect(recent.lines.count == 6)
    }

    @Test func fleetBarsOwnBucketAndARecordersOfTheSameStretchReadBackEachItsOwn() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "fleetbar-recorder-mixed-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let files = HistoryFiles(directory: directory)
        var own = HistoryBucket(start: Self.noon, tier: .tenMinutes)
        own.add(answered: true, values: [(.cpu, 70)])
        try files.append([Self.bucket(0, cpu: 10)]) { _ in 86_400 }
        try files.append([own]) { _ in 86_400 }
        try files.append([Self.bucket(0, cpu: 20)]) { _ in 86_400 }
        let read = files.read(.tenMinutes, since: .distantPast)
        #expect(read.map(\.source) == [.rounds, .recorder])
        #expect(read.first?[.cpu]?.mean == 70)
        // The recorder's two lines of it add up.
        #expect(read.last?[.cpu]?.mean == 15)
    }

    @Test func fleetBarTakesOnlyRecorderLinesFromWhenItAskedAndNotFromTheFuture() {
        let now = Self.noon.addingTimeInterval(3_600)
        var own = HistoryBucket(start: Self.noon, tier: .tenMinutes)
        own.add(answered: true, values: [(.cpu, 1)])
        let answer = AgentHistory(recorder: nil, lines: [
            Self.bucket(-20, cpu: 1).line,
            Self.bucket(0, cpu: 2).line,
            own.line,
            "garbage",
            Self.bucket(10, cpu: 3).line + "\tcpu=nan",
            Self.bucket(30, cpu: 4).line,
            Self.bucket(120, cpu: 5).line,
        ])
        let taken = answer.buckets(since: Self.noon.addingTimeInterval(5 * 60), now: now)
        #expect(taken.map { $0[.cpu]?.mean } == [2, 4])
    }

    @Test func theSessionAnswersAHistoryLineWithItsHandler() async throws {
        final class NoRounds: AgentRoundSource {
            func round(_ request: AgentRequest) async -> AgentRound? { nil }
        }
        let status = RecorderStatus(version: AgentProtocol.version, interval: 600, newest: 1_796_126_400, pending: 0, started: 1_796_000_000)
        let session = AgentSession(source: NoRounds()) { request in
            AgentHistory(recorder: status, lines: [Self.bucket(0, cpu: Double(request.since % 100)).line])
        }
        let reply = try AgentLines.decode(AgentReply.self, from: try #require(await session.reply(to: Array("history 7 since=42".utf8))))
        #expect(reply.id == 7)
        #expect(reply.history?.recorder == status)
        #expect(reply.history?.buckets(since: .distantPast, now: Self.noon.addingTimeInterval(600)).first?[.cpu]?.mean == 42)
        let refused = try AgentLines.decode(AgentReply.self, from: try #require(await session.reply(to: Array("history 7 since=0x1".utf8))))
        #expect(refused.id == nil && refused.error != nil)
        let without = AgentSession(source: NoRounds())
        let none = try AgentLines.decode(AgentReply.self, from: try #require(await without.reply(to: Array("history 8 since=1".utf8))))
        #expect(none.id == 8 && none.history == nil && none.error != nil)
    }

    // MARK: What status and doctor say

    @Test func doctorGivesTheNewestBucketsAgeWithWhenFleetBarLastHeard() throws {
        // FleetBar heard at 15:41 (Tokyo); the newest bucket ended at 15:30.
        let checked = Date(timeIntervalSince1970: 1_796_107_260)
        let status = RecorderStatus(version: "1.2.0", interval: 600, newest: 1_796_106_000, pending: 0, started: 1_796_103_033)
        let fresh = FleetSnapshot.Agent.Recorder(running: status, checked: checked, now: checked)
        #expect(fresh.newestAgeSeconds == 660 && fresh.checkedAgeSeconds == 0)
        #expect(FleetCLI.recorderText(fresh) == "running 1.2.0, newest 11m old, checked 0s ago")
        // Just before the hourly check: the newest bucket's age has grown,
        // and the line says how long ago FleetBar asked.
        let later = FleetSnapshot.Agent.Recorder(running: status, checked: checked, now: checked.addingTimeInterval(3_590))
        #expect(later.newestAgeSeconds == 4_250 && later.checkedAgeSeconds == 3_590)
        #expect(FleetCLI.recorderText(later) == "running 1.2.0, newest 71m old, checked 60m ago")
        let json = AgentLines.encode(later)
        #expect(json.contains(#""checkedAgeSeconds":3590"#))
        #expect(json.contains(#""newestAgeSeconds":4250"#))
        // A recorder that never answered has neither.
        #expect(FleetCLI.recorderText(FleetSnapshot.Agent.Recorder(state: "stopped")) == "stopped")
    }

    // MARK: The service FleetBar installs

    @Test func theUnitRunsTheRecorderQuietlyWithoutNetworkOrRoot() {
        let unit = RecorderUnit.linux
        for line in [
            "ExecStart=%h/.local/bin/fleetbar-agent record", "Restart=on-failure", "Nice=19", "IOSchedulingClass=idle",
            "MemoryMax=64M", "RestrictAddressFamilies=AF_UNIX", "NoNewPrivileges=yes", "WantedBy=default.target",
        ] {
            #expect(unit.contains("\n" + line + "\n"), "\(line)")
        }
        #expect(!unit.contains("User="))
        #expect(!unit.contains("ListenStream"))
        #expect(RecorderUnit.path(.linux) == ".config/systemd/user/fleetbar-recorder.service")
        #expect(RecorderUnit.path(.darwin) == "Library/LaunchAgents/local.fleetbar.recorder.plist")
    }

    #if os(macOS)
    @Test func thePlistIsAValidLaunchAgent() throws {
        let plist = try #require(PropertyListSerialization.propertyList(from: Data(RecorderUnit.darwin.utf8), format: nil) as? [String: Any])
        #expect(plist["Label"] as? String == "local.fleetbar.recorder")
        #expect(plist["ProgramArguments"] as? [String] == ["/bin/sh", "-c", #"exec "$HOME/.local/bin/fleetbar-agent" record"#])
        #expect(plist["RunAtLoad"] as? Bool == true)
        #expect(plist["KeepAlive"] as? Bool == true)
        #expect(plist["ProcessType"] as? String == "Background")
        #expect(plist["LowPriorityIO"] as? Bool == true)
        #expect(plist["Sockets"] == nil)
    }
    #endif

    @Test func theScriptsTouchOnlyFleetBarsFiles() {
        let sha = String(repeating: "ab", count: 32)
        for platform in [RecorderUnit.Platform.linux, .darwin] {
            for script in [
                RecorderUnit.enableScript(platform, sha256: sha, restart: false),
                RecorderUnit.enableScript(platform, sha256: sha, restart: true),
                RecorderUnit.disableScript(platform),
            ] {
                // Every file or folder named under the home is fleetbar's,
                // but the service manager's own folder, made only when it
                // is missing.
                let paths = script.components(separatedBy: "\"$HOME/").dropFirst().map { $0.prefix { $0 != "\"" } }
                #expect(!paths.isEmpty)
                for path in paths where path != ".config/systemd/user" && path != "Library/LaunchAgents" {
                    #expect(path.contains("fleetbar"), "\(path)")
                }
                #expect(!script.contains("sudo"))
            }
            #expect(RecorderUnit.enableScript(platform, sha256: sha, restart: false).contains(sha))
        }
        #expect(RecorderUnit.enableScript(.linux, sha256: "x", restart: true).contains(#"systemctl --user restart "$s"; if"#))
        #expect(RecorderUnit.disableScript(.linux).contains("disable --now fleetbar-recorder.service"))
        #expect(RecorderUnit.disableScript(.darwin).contains(#"launchctl bootout "$g/local.fleetbar.recorder""#))
    }
}
