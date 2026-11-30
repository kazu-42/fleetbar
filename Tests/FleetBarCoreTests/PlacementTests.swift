@testable import FleetBarAgentKit
@testable import FleetBarCore
import Foundation
import Testing

@Suite struct PlacementTests {
    private let snapshot = SnapshotFixtures.snapshot()

    @Test func theRoomiestFreshReachableHostWins() {
        let result = Placement.pick(snapshot, PlacementRequirements())
        // 15.5 free cores beats 7.5; the busy Mac over SSH comes last; the
        // host that stopped answering hours ago is not considered.
        #expect(result.best?.name == "Build VM")
        #expect(result.best?.ssh == "build-vm")
        #expect(result.candidates.map(\.name) == ["Build VM", "This Mac", "Studio Mac", "Old VM"])
        #expect(result.candidates.map(\.rank) == [1, 2, 3, nil])
        #expect(result.candidates[3].reasons == [.unreachable, .stale])
        #expect(!result.candidates[3].considered)
    }

    @Test func requirementsRuleOutHostsThatCannotTakeTheWork() {
        // 8 free cores: only the Linux server has them.
        var result = Placement.pick(snapshot, PlacementRequirements(cores: 8))
        #expect(result.best?.name == "Build VM")
        #expect(result.candidates.first { $0.name == "This Mac" }?.reasons == [.cores])
        // 20 GiB of memory: This Mac has 16 available.
        result = Placement.pick(snapshot, PlacementRequirements(memoryBytes: 20 << 30, only: ["This Mac", "studio-mac"]))
        #expect(result.best?.name == nil)
        #expect(result.candidates.first { $0.name == "This Mac" }?.reasons == [.memory])
        #expect(result.candidates.first { $0.name == "Studio Mac" }?.reasons == [.memory])
        #expect(result.candidates.first { $0.name == "Build VM" }?.reasons == [.notListed])
        // The roomiest disk counts, not the first: /data has 900 GB free.
        result = Placement.pick(snapshot, PlacementRequirements(diskBytes: 500_000_000_000))
        #expect(result.best?.name == "Build VM")
        #expect(result.candidates.first { $0.name == "Build VM" }?.maxDiskMount == "/data")
        #expect(result.candidates.first { $0.name == "This Mac" }?.reasons == [.disk])
    }

    @Test func excludedHostsAreLeftOutByNameOrSSHDestination() {
        let result = Placement.pick(snapshot, PlacementRequirements(exclude: ["build-vm"]))
        #expect(result.best?.name == "This Mac")
        #expect(result.best?.ssh == nil)
        #expect(result.candidates.first { $0.name == "Build VM" }?.reasons == [.excluded])
    }

    @Test func aStaleReadingIsNotTrusted() {
        // Five seconds is too old for this caller: only the Mac over SSH
        // (2 s) is fresh, and it is busy and full.
        let tight = FleetCLI.restaled(snapshot, maxAge: 4)
        let result = Placement.pick(tight, PlacementRequirements(cores: 1))
        #expect(result.best?.name == nil)
        #expect(result.candidates.first { $0.name == "Build VM" }?.reasons == [.stale])
        #expect(result.candidates.first { $0.name == "Studio Mac" }?.reasons == [.cores])
    }

    @Test func busyHostsRankLast() {
        // Load reaching 0.9 per core, under a tenth of memory available, or
        // memory pressure makes a host busy.
        #expect(FleetSnapshot.Headroom.isBusy(loadPerCore: 0.9, availableBytes: 50, totalBytes: 100, pressure: nil))
        #expect(!FleetSnapshot.Headroom.isBusy(loadPerCore: 0.89, availableBytes: 50, totalBytes: 100, pressure: "normal"))
        #expect(FleetSnapshot.Headroom.isBusy(loadPerCore: 0.1, availableBytes: 9, totalBytes: 100, pressure: nil))
        #expect(FleetSnapshot.Headroom.isBusy(loadPerCore: 0.1, availableBytes: 50, totalBytes: 100, pressure: "warning"))
        #expect(!FleetSnapshot.Headroom.isBusy(loadPerCore: nil, availableBytes: 50, totalBytes: 100, pressure: nil))
    }

    @Test(arguments: [
        ("8G", Int64(8) << 30), ("8g", Int64(8) << 30), ("8GB", Int64(8) << 30), ("8GiB", Int64(8) << 30),
        ("512M", Int64(512) << 20), ("1.5T", Int64(1.5 * 1_099_511_627_776)), ("64K", Int64(64) << 10),
        ("1000", 1000), ("20 G", nil), ("", nil), ("G", nil), ("8X", nil), ("-1G", nil), ("1e3", nil), ("８G", nil),
    ] as [(String, Int64?)])
    func sizesArePowersOf1024(text: String, bytes: Int64?) {
        #expect(Placement.parseSize(text) == bytes)
    }
}

@Suite struct RefreshPlanTests {
    @Test func aFreshReadingNeedsNoRound() {
        #expect(RefreshPlan.decide(age: 10, hasProcesses: false, wantsProcesses: false, maxAge: 120, inFlight: false, sinceRefresh: nil) == .fresh)
        // A reading of the last few seconds is fresh whatever is asked:
        // --refresh (age 0) cannot make a host run rounds back to back.
        #expect(RefreshPlan.decide(age: 2, hasProcesses: false, wantsProcesses: false, maxAge: 0, inFlight: false, sinceRefresh: nil) == .fresh)
    }

    @Test func anOldReadingOrMissingProcessesStartAROund() {
        #expect(RefreshPlan.decide(age: 300, hasProcesses: true, wantsProcesses: false, maxAge: 120, inFlight: false, sinceRefresh: nil) == .start)
        #expect(RefreshPlan.decide(age: nil, hasProcesses: false, wantsProcesses: false, maxAge: 120, inFlight: false, sinceRefresh: nil) == .start)
        #expect(RefreshPlan.decide(age: 10, hasProcesses: false, wantsProcesses: true, maxAge: 120, inFlight: false, sinceRefresh: nil) == .start)
        #expect(RefreshPlan.decide(age: 10, hasProcesses: true, wantsProcesses: true, maxAge: 120, inFlight: false, sinceRefresh: nil) == .fresh)
        #expect(RefreshPlan.decide(age: 10, hasProcesses: false, wantsProcesses: false, maxAge: 0, inFlight: false, sinceRefresh: 30) == .start)
    }

    @Test func aRunningRoundIsWaitedForAndRefreshesAreSpacedOut() {
        #expect(RefreshPlan.decide(age: 300, hasProcesses: false, wantsProcesses: true, maxAge: 120, inFlight: true, sinceRefresh: nil) == .wait)
        #expect(RefreshPlan.decide(age: 300, hasProcesses: false, wantsProcesses: false, maxAge: 120, inFlight: false, sinceRefresh: 4.9) == .tooSoon)
        #expect(RefreshPlan.decide(age: 300, hasProcesses: false, wantsProcesses: false, maxAge: 120, inFlight: false, sinceRefresh: 5) == .start)
    }
}
