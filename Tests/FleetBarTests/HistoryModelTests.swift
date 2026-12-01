@testable import FleetBar
import FleetBarCore
import Foundation
import Testing

/// The model and the history on disk: read back at launch, kept for a
/// renamed host, removed with a removed one.
@MainActor
@Suite(.serialized) struct HistoryModelTests {
    @Test func aRenamedHostKeepsItsHistoryAndARemovedOneLosesIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "fleetbar-history-model-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let hosts = HostStore(url: directory.appending(path: "hosts.json"))
        // A destination that fails at once, so the server's rounds cost nothing.
        let vm = HostEntry(name: "Build VM", ssh: "build-vm.invalid")
        try hosts.save([HostEntry.thisMac, vm])
        let history = HistoryStore(directory: directory.appending(path: "history"))
        // Already on disk: This Mac, the VM, and a host hosts.json no longer has.
        var bucket = HistoryBucket(start: Date().addingTimeInterval(-3_600), tier: .minute)
        bucket.add(answered: true, values: [(.cpu, 42)])
        for key in ["local", "ssh:build-vm.invalid", "ssh:gone.invalid"] {
            history.append([bucket], key: key)
        }
        history.flush()
        func folder(_ key: String) -> Bool {
            FileManager.default.fileExists(atPath: directory.appending(path: "history").appending(path: HistoryStore.folder(for: key)).path(percentEncoded: false))
        }
        func hasOld(_ name: String) -> Bool {
            model.history(of: name)?.buckets(.minute, seconds: 86_400, now: Date()).contains { $0[.cpu]?.mean == 42 } == true
        }
        let defaults = UserDefaults(suiteName: "fleetbar-history-tests-\(UUID().uuidString)")!
        let model = MonitorModel(store: hosts, defaults: defaults, controlDirectory: .some(nil), agents: false, history: history)
        #expect(model.startHeadless(popoverOpen: false))
        // Read back in the background.
        let deadline = ContinuousClock.now + .seconds(5)
        while !(hasOld("Build VM") && hasOld("This Mac")), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(hasOld("Build VM") && hasOld("This Mac"))
        history.flush()
        #expect(!folder("ssh:gone.invalid"))
        #expect(folder("ssh:build-vm.invalid"))

        // Renamed, the same destination: its history comes along.
        try hosts.save([HostEntry.thisMac, HostEntry(name: "Renamed VM", ssh: vm.ssh)])
        model.reloadHosts()
        #expect(hasOld("Renamed VM"))
        history.flush()
        #expect(folder("ssh:build-vm.invalid"))

        // hosts.json gone for a moment (an editor saving it): the default
        // list it gives deletes nothing, and the VM reads its history back.
        try FileManager.default.removeItem(at: hosts.url)
        model.reloadHosts()
        history.flush()
        #expect(folder("ssh:build-vm.invalid"))
        try hosts.save([HostEntry.thisMac, HostEntry(name: "Renamed VM", ssh: vm.ssh)])
        model.reloadHosts()
        let back = ContinuousClock.now + .seconds(5)
        while !hasOld("Renamed VM"), ContinuousClock.now < back {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(hasOld("Renamed VM"))

        // Removed: its history goes.
        try hosts.save([HostEntry.thisMac])
        model.reloadHosts()
        history.flush()
        #expect(!folder("ssh:build-vm.invalid"))
        #expect(folder("local"))
        await model.stopSampling()
    }
}
