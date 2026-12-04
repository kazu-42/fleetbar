@testable import FleetBar
import FleetBarAgentKit
import FleetBarCore
import Foundation
import Testing

/// This Mac's connection cells in the running model: its rounds carry its
/// way out, from the path macOS reports and the servers' rounds. A live
/// test: it reads this Mac and runs ssh to a name that cannot resolve.
@MainActor
@Suite(.serialized) struct LocalConnectivityTests {
    @Test func thisMacsRoundsCarryItsWayOutFromThePathAndTheServersRounds() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "fleetbar-local-link-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let hosts = HostStore(url: directory.appending(path: "hosts.json"))
        // A server that never answers: its rounds fail at once.
        try hosts.save([HostEntry.thisMac, HostEntry(name: "Build VM", ssh: "build-vm.invalid")])
        let defaults = UserDefaults(suiteName: "fleetbar-local-link-tests-\(UUID().uuidString)")!
        let model = MonitorModel(store: hosts, defaults: defaults, controlDirectory: .some(nil), agents: false)
        // The open interval: a round every few seconds.
        #expect(model.startHeadless(popoverOpen: true))
        defer { Task { await model.stopSampling() } }

        func local() -> [HistorySample] {
            model.history(of: "This Mac")?.samples.elements ?? []
        }
        func wait(_ seconds: Double, until condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
        }

        // No path from macOS yet (the headless model watches none): no verdict.
        try await wait(10) { local().count >= 1 }
        #expect(local().first?.link == nil)

        // A path, but the only server does not answer: This Mac reads down
        // (the same as when every server is down at once).
        model.pathChanged(PathState(status: .satisfied, interface: .wifi), at: Date())
        let seen = local().count
        try await wait(20) { local().dropFirst(seen).contains { $0.link != nil } }
        #expect(local().dropFirst(seen).compactMap(\.link).allSatisfy { !$0 })
        #expect(local().dropFirst(seen).contains { $0.link == false })

        // The path goes: down, whatever the servers say.
        let dropped = Date()
        model.pathChanged(PathState(status: .unsatisfied, interface: nil), at: dropped)
        let before = local().count
        try await wait(10) { local().count > before }
        #expect(local().dropFirst(before).first?.link == false)
        #expect(model.pathLog.changes.map(\.to.status) == [.satisfied, .unsatisfied])

        // The popover's cells show the verdicts: grey first, then red.
        let card = try #require(model.cards.first { $0.host.isLocal })
        #expect(card.connectivity.contains(.failed))
        #expect(!card.connectivity.contains(.answered))

        // fleetbar status: This Mac's connection, without any name.
        let snapshot = model.snapshot(hosts: nil, processes: false, maxAge: 120)
        let mac = try #require(snapshot.hosts.first { $0.kind == .local })
        #expect(mac.connectivity == FleetSnapshot.Connectivity(path: "unsatisfied", interface: nil, changedAt: dropped, lastRound: "down"))
        #expect(snapshot.hosts.first { $0.kind != .local }?.connectivity == nil)
    }

    @Test func aPathReadsAsItsStatusAndInterfaceWithoutAnyName() {
        #expect(PathText.state(PathState(status: .satisfied, interface: .wifi)) == "接続（Wi-Fi）")
        #expect(PathText.state(PathState(status: .satisfied, interface: .wiredEthernet)) == "接続（有線）")
        #expect(PathText.state(PathState(status: .requiresConnection, interface: .other)) == "接続待ち（その他）")
        #expect(PathText.state(PathState(status: .unsatisfied, interface: nil)) == "切断")
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        // 2026-12-01 15:41:07 in Tokyo.
        let date = Date(timeIntervalSince1970: 1_796_107_267)
        #expect(PathText.time(date, now: date.addingTimeInterval(60), calendar: tokyo) == "15:41:07")
        #expect(PathText.time(date, now: date.addingTimeInterval(86_400), calendar: tokyo) == "12/1 15:41:07")
    }
}
