import AppKit
import FleetBarCore
import Testing

@Suite struct MenuBarIconTests {
    private func host(_ cpu: Double?, failures: Int = 0) -> MenuBarIcon.HostInput {
        MenuBarIcon.HostInput(cpuPercent: cpu, consecutiveFailures: failures)
    }

    @Test(arguments: [
        (0.0, MenuBarIcon.GaugeLevel.empty), (16.9, .empty),
        (17, .third), (41.9, .third),
        (42, .half), (58.9, .half),
        (59, .twoThirds), (83.9, .twoThirds),
        (84, .full), (100, .full), (250, .full),
    ])
    func cpuPicksTheNearestNeedle(cpu: Double, level: MenuBarIcon.GaugeLevel) {
        #expect(MenuBarIcon.level(forCPU: cpu) == level)
    }

    @Test func theBusiestReachableHostDrivesTheGauge() {
        #expect(MenuBarIcon.state(for: [host(10), host(65), host(30)]) == .gauge(.twoThirds))
    }

    @Test func aHostWhoseLastRoundFailedDoesNotCount() {
        #expect(MenuBarIcon.state(for: [host(10), host(95, failures: 1)]) == .gauge(.empty))
    }

    @Test func twoFailuresInARowTurnTheIconIntoAWarning() {
        #expect(MenuBarIcon.state(for: [host(10), host(nil, failures: 2)]) == .warning)
        #expect(MenuBarIcon.state(for: [host(90), host(50, failures: 7)]) == .warning)
    }

    @Test func aBrokenHostsFileIsAWarning() {
        #expect(MenuBarIcon.state(for: [host(10)], configurationError: true) == .warning)
    }

    @Test func noReadingYetShowsAnEmptyGauge() {
        #expect(MenuBarIcon.state(for: []) == .gauge(.empty))
        #expect(MenuBarIcon.state(for: [host(nil)]) == .gauge(.empty))
    }

    @Test func symbolNamesExistInSFSymbols() {
        let icons = MenuBarIcon.GaugeLevel.allCases.map(MenuBarIcon.gauge) + [.warning]
        #expect(icons.map(\.symbolName) == [
            "gauge.with.dots.needle.0percent",
            "gauge.with.dots.needle.33percent",
            "gauge.with.dots.needle.50percent",
            "gauge.with.dots.needle.67percent",
            "gauge.with.dots.needle.100percent",
            "exclamationmark.triangle",
        ])
        for icon in icons {
            #expect(NSImage(systemSymbolName: icon.symbolName, accessibilityDescription: nil) != nil, "\(icon.symbolName)")
        }
    }
}
