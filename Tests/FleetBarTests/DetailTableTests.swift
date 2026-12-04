import AppKit
@testable import FleetBar
import FleetBarCore
import Observation
import SwiftUI
import Testing

/// The detail window's tables are laid out by SwiftUI alone. SwiftUI's
/// `Table` is AppKit's NSTableView with automatic row heights, which
/// re-entered its own row-height cache when a new order moved rows (the
/// processes are sorted again every round) and when an accessibility client
/// read cells out of sight; AppKit logged "Application performed a
/// reentrant operation in its NSTableView delegate", which it says will
/// become an assert.
@MainActor
@Suite(.serialized) struct DetailTableTests {
    /// `--check-windows --pane` takes every pane by its name (the parser
    /// lives in FleetBarCore, without the app's modules).
    @Test func theWindowCheckTakesEveryPaneByName() {
        #expect(CLICommand.checkPanes == StatsModule.allCases.map(\.rawValue))
    }

    @Test(arguments: [StatsModule.cpu, .memory, .network])
    func aPaneDrawsItsTablesWithoutAppKit(module: StatsModule) throws {
        let now = Date(timeIntervalSinceReferenceDate: 815_000_000)
        let host = module == .network ? SampleHost.linuxServer(now: now) : SampleHost.thisMac(now: now)
        let pane = PaneState(detail: host.detail, module: module)
        let (window, hosting) = show(pane, now: now)
        defer { window.close() }
        settle(hosting)
        #expect(tables(in: hosting).isEmpty, "an NSTableView in the \(module.rawValue) pane")
    }

    @Test func aNewOrderOfTheProcessesLeavesAppKitQuiet() throws {
        let now = Date(timeIntervalSinceReferenceDate: 815_000_000)
        let mac = SampleHost.thisMac(now: now)
        let pane = PaneState(detail: mac.detail, module: .cpu)
        let (window, hosting) = show(pane, now: now)
        defer { window.close() }
        let processes = try #require(mac.detail.reading?.processTable?.byCPU)

        let log = StandardErrorCapture()
        settle(hosting)
        for round in 1 ... 3 {
            // Another round: the busiest processes trade places.
            let next = processes.enumerated().map { index, process in
                ProcessUsage(
                    pid: process.pid, command: process.command, user: process.user,
                    cpuPercent: Double((index * 37 + round * 53) % 100),
                    residentBytes: process.residentBytes, commandLine: process.commandLine
                )
            }
            pane.detail.reading?.processTable = ProcessTable(processes: next, date: now.addingTimeInterval(Double(round) * 3), allUsers: true)
            settle(hosting)
        }
        let output = log.finish()
        #expect(!output.contains("reentrant operation"), "AppKit said: \(output)")
    }

    private func show(_ pane: PaneState, now: Date) -> (NSWindow, NSView) {
        let hosting = NSHostingView(rootView: VStack(spacing: 0) {
            PaneView(pane: pane, now: now)
        })
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 780), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        return (window, hosting)
    }

    private func settle(_ view: NSView) {
        for _ in 0 ..< 4 {
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }

    private func tables(in view: NSView) -> [NSTableView] {
        ((view as? NSTableView).map { [$0] } ?? []) + view.subviews.flatMap { tables(in: $0) }
    }
}

/// One host's pane, whose detail the test changes.
@MainActor @Observable private final class PaneState {
    var detail: HostDetail
    var module: StatsModule

    init(detail: HostDetail, module: StatsModule) {
        self.detail = detail
        self.module = module
    }
}

private struct PaneView: View {
    let pane: PaneState
    let now: Date

    var body: some View {
        HostDetailView(detail: pane.detail, module: .constant(pane.module), range: .constant(.fiveMinutes), now: now)
    }
}

/// What the process writes to standard error until `finish`, where AppKit
/// logs its warnings.
private final class StandardErrorCapture {
    private let pipe = Pipe()
    private let saved: Int32

    init() {
        fflush(stderr)
        saved = dup(STDERR_FILENO)
        dup2(pipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO)
    }

    func finish() -> String {
        fflush(stderr)
        dup2(saved, STDERR_FILENO)
        close(saved)
        pipe.fileHandleForWriting.closeFile()
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }
}
