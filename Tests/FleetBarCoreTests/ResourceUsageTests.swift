import Darwin
import FleetBarCore
import Foundation
import Testing

@Suite struct ResourceUsageTests {
    private func spin(seconds: Double) -> Double {
        let clock = ContinuousClock()
        let end = clock.now + .milliseconds(Int(seconds * 1_000))
        var sum = 0.0
        while clock.now < end {
            for value in 0 ..< 1_000 { sum += sin(Double(value)) }
        }
        return sum
    }

    @Test func ownTimeIsInSecondsLikeGetrusage() throws {
        _ = spin(seconds: 0.2)
        var reference = rusage()
        let usage = try #require(ResourceUsage.current())
        getrusage(RUSAGE_SELF, &reference)
        let user = Double(reference.ru_utime.tv_sec) + Double(reference.ru_utime.tv_usec) / 1_000_000
        // Mach units are 125/3 ns on Apple silicon; read raw they would
        // come out 40 times too small.
        #expect(usage.userSeconds > 0.1)
        #expect(abs(usage.userSeconds - user) < max(0.05, user * 0.05))
    }

    @Test func burningCPUShowsUpInOwnTime() throws {
        let before = try #require(ResourceUsage.current())
        _ = spin(seconds: 0.3)
        let used = try #require(ResourceUsage.current()).since(before)
        #expect(used.ownSeconds >= 0.2)
        #expect(used.interruptWakeups < 100_000)
    }

    @Test func aReapedChildCountsAsChildTime() async throws {
        let before = try #require(ResourceUsage.current())
        let output = await ProcessRunner.run(
            "/bin/sh",
            arguments: ["-c", "i=0; while [ $i -lt 100000 ]; do i=$((i+1)); done; echo done"],
            timeout: 30
        )
        #expect(output == "done\n")
        // The termination handler reaps the child just after its output ends.
        try await Task.sleep(for: .milliseconds(200))
        let used = try #require(ResourceUsage.current()).since(before)
        #expect(used.childSeconds > 0.05)
    }

    @Test func anotherUsersProcessCannotBeRead() {
        // launchd belongs to root.
        #expect(ResourceUsage.current(pid: 1) == nil || getuid() == 0)
    }

    @Test func machTimeConvertsToSeconds() {
        #expect(MachTime.nanosecondsPerUnit > 0)
        #expect(abs(MachTime.seconds(UInt64(1_000_000_000 / MachTime.nanosecondsPerUnit)) - 1) < 1e-6)
    }
}

@Suite struct BenchReportTests {
    private let usage = ResourceUsage(
        userSeconds: 0.06,
        systemSeconds: 0.03,
        childUserSeconds: 0.2,
        childSystemSeconds: 0.07,
        interruptWakeups: 18,
        idleWakeups: 9
    )

    private func report(window: Double = 90) -> BenchReport {
        BenchReport(
            mode: .closed,
            openInterval: 3,
            closedInterval: 30,
            lowPowerMode: false,
            warmup: 2.4,
            window: window,
            usage: usage,
            processesStarted: 6,
            hosts: [
                .init(name: "This Mac", isLocal: true, rounds: 3, readings: 3, failures: 0),
                .init(name: "Build VM", isLocal: false, rounds: 3, readings: 2, failures: 1),
            ]
        )
    }

    @Test func percentagesAreSharesOfOneCoreOverTheWindow() {
        let report = report()
        #expect(abs(report.ownPercent - 0.1) < 1e-9)
        #expect(abs(report.childPercent - 0.3) < 1e-9)
        #expect(abs(report.totalPercent - 0.4) < 1e-9)
        #expect(abs(report.interruptWakeupsPerSecond - 0.2) < 1e-9)
        #expect(abs(report.idleWakeupsPerSecond - 0.1) < 1e-9)
    }

    @Test func anEmptyWindowReportsZeroInsteadOfDividing() {
        let report = report(window: 0)
        #expect(report.totalPercent == 0)
        #expect(report.idleWakeupsPerSecond == 0)
    }

    @Test func theTextNamesTheStateHostsAndCosts() {
        let text = report().text
        #expect(text.hasPrefix("FleetBar bench: popover closed, rounds every 30 s (Low Power Mode off), 2 hosts"))
        #expect(text.contains("This Mac (local)"))
        #expect(text.contains("Build VM (ssh)"))
        #expect(text.contains("total                    0.360 s    0.400%"))
        #expect(text.contains("processes started     6"))
        #expect(text.contains("0.20/s interrupt, 0.10/s package idle"))
    }
}
