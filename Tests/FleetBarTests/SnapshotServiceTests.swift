@testable import FleetBar
import FleetBarCore
import Foundation
import Testing

/// The app's snapshot service with its real model, reading this Mac only.
@MainActor
@Suite(.serialized) struct SnapshotServiceTests {
    private func model() throws -> (MonitorModel, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "fleetbar-service-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = HostStore(url: directory.appending(path: "hosts.json"))
        try store.save([HostEntry.thisMac])
        let defaults = UserDefaults(suiteName: "fleetbar-service-tests-\(UUID().uuidString)")!
        let model = MonitorModel(store: store, defaults: defaults, controlDirectory: .some(nil), agents: false)
        return (model, directory)
    }

    /// Until this Mac has a reading (past its baseline), at most 10 s.
    private func firstReading(_ model: MonitorModel) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while model.snapshot(hosts: nil, processes: false, maxAge: 120).hosts.first?.sampledAt == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    @Test func theSocketAnswersWithWhatTheModelHolds() async throws {
        let (model, directory) = try model()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(model.startHeadless(popoverOpen: false))
        await firstReading(model)
        // A directory of the test's own: the server refuses one it does not
        // own, such as /tmp itself.
        let socketDirectory = "/tmp/fbsvc-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: socketDirectory) }
        let path = socketDirectory + "/fleetbar.sock"
        model.serveSnapshots(at: path)
        defer { model.stopServingSnapshots() }

        let data = try await Task.detached {
            try SnapshotClient.send(SnapshotRequest(request: .snapshot), to: path, timeout: 3).get()
        }.value
        let snapshot = try FleetSnapshot.decoder.decode(FleetSnapshot.self, from: data)
        #expect(snapshot.appRunning)
        #expect(snapshot.hosts.map(\.name) == ["This Mac"])
        let mac = try #require(snapshot.hosts.first)
        #expect(mac.source == .native && mac.kind == .local && mac.reachable && !mac.stale)
        #expect((mac.cores?.logical ?? 0) > 0)
        #expect((mac.memory?.availableBytes ?? 0) > 0)
        // A closed popover's rounds read no processes; a snapshot alone
        // does not start one to get them.
        #expect(mac.processes == nil)
        await model.stopSampling()
    }

    @Test func aRefreshRunsARoundOnlyWhenItIsNeededAndNotTooOften() async throws {
        let (model, directory) = try model()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(model.startHeadless(popoverOpen: false))
        await firstReading(model)
        let rounds = model.roundCounts.first?.counts.rounds ?? 0

        // Fresh enough: nothing runs.
        var snapshot = await model.refresh(hosts: nil, processes: false, maxAge: 120, timeout: 5)
        #expect(model.roundCounts.first?.counts.rounds == rounds)
        // Processes are asked for and the reading has none: one round.
        snapshot = await model.refresh(hosts: ["This Mac"], processes: true, maxAge: 120, timeout: 8)
        #expect(model.roundCounts.first?.counts.rounds == rounds + 1)
        let mac = try #require(snapshot.hosts.first)
        #expect(mac.processes != nil)
        #expect(mac.processScope == .user)
        #expect((mac.ageSeconds ?? 99) < 3)
        // At once again, even with every reading called stale: the round of
        // a moment ago is the newest there may be.
        _ = await model.refresh(hosts: nil, processes: false, maxAge: 0, timeout: 5)
        #expect(model.roundCounts.first?.counts.rounds == rounds + 1)
        await model.stopSampling()
    }

    @Test func processesAfterAPlainRefreshAreNotHeldBackByIt() async throws {
        let (model, directory) = try model()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(model.startHeadless(popoverOpen: false))
        await firstReading(model)
        let rounds = model.roundCounts.first?.counts.rounds ?? 0
        // A plain refresh 6 s after the first reading runs a round without
        // processes…
        try await Task.sleep(for: .seconds(RefreshPlan.minimumInterval + 1))
        _ = await model.refresh(hosts: nil, processes: false, maxAge: 0, timeout: 5)
        #expect(model.roundCounts.first?.counts.rounds == rounds + 1)
        // …and asking for processes right after still gets them.
        let snapshot = await model.refresh(hosts: nil, processes: true, maxAge: 120, timeout: 8)
        #expect(model.roundCounts.first?.counts.rounds == rounds + 2)
        #expect(snapshot.hosts.first?.processes != nil)
        await model.stopSampling()
    }
}
