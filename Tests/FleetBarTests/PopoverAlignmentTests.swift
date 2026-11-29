import AppKit
@testable import FleetBar
import FleetBarCore
import SwiftUI
import Testing

/// The popover's hosts line up: each section starts on the same line in
/// every column, and inside a section the hosts show the same rows in the
/// same order. This Mac has more to say (kinds of cores, the memory
/// pressure, a battery), which once pushed its sections below the other
/// columns'.
@MainActor
@Suite(.serialized) struct PopoverAlignmentTests {
    private let now = Date(timeIntervalSinceReferenceDate: 815_000_000)

    private var hosts: [SampleHost] {
        [SampleHost.thisMac(now: now), SampleHost.linuxServer(now: now), SampleHost.macOverSSH(now: now)]
    }

    @Test func aSectionAnyHostHasIsARowForAll() {
        let cards = hosts.map(\.card)
        #expect(PopoverSection.shown(for: cards) == [.cpu, .processes, .gpu, .memory, .disk, .network, .battery])
        // A Linux server alone: no GPU and no battery to show.
        #expect(PopoverSection.shown(for: [cards[1]]) == [.cpu, .processes, .memory, .disk, .network])
        // The server has no GPU: its cell in that row is a placeholder.
        #expect(!PopoverSection.gpu.has(cards[1].reading))
        #expect(PopoverSection.battery.has(cards[0].reading))
    }

    @Test func everyHostShowsTheSameRowsInASection() throws {
        let readings = try hosts.map { try #require($0.card.reading) }
        #expect(Set(readings.map { Figures.cpuPopover($0).map(\.label) }).count == 1)
        #expect(Set(readings.map { Figures.memoryPopover($0).map(\.label) }).count == 1)
        #expect(Set(readings.compactMap(\.disks.first).map { Figures.disk($0).map(\.label) }).count == 1)
        #expect(Set(readings.map { Figures.diskRates($0.diskIO).map(\.label) }).count == 1)
        #expect(Set(readings.map { Figures.traffic($0).map(\.label) }).count == 1)
        let gpus = readings.compactMap(\.gpus.first)
        #expect(gpus.count == 2)
        #expect(Set(gpus.map { Figures.gpuPopover($0).map(\.label) }).count == 1)
        // This Mac's kinds of cores are not among the shared rows.
        #expect(!Figures.cpuPopover(readings[0]).contains { $0.label.contains("コア") })
        #expect(!Figures.cpuKinds(readings[0]).isEmpty)
    }

    @Test func eachSectionsTitlesStartOnOneLine() {
        let tops = SectionTops()
        let hosting = NSHostingView(rootView: HostColumns(cards: hosts.map(\.card), scrolls: false, sectionTops: tops))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 802, height: 1_000), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = hosting
        for _ in 0 ..< 5 {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        let spreads = tops.spreads()
        #expect(spreads.map(\.section) == PopoverSection.allCases)
        for row in spreads {
            #expect(row.tops.count == 3, "\(row.section) was reported by \(row.tops.count) columns")
            #expect(row.spread <= 1, "\(row.section) titles at \(row.tops)")
        }
    }
}
