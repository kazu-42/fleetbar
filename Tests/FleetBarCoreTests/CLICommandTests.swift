import FleetBarCore
import Testing

@Suite struct CLICommandTests {
    @Test func noFlagsStartTheApp() {
        #expect(CLICommand.parse([]) == .app)
        // Launch Services and Xcode add single-dash flags of their own.
        #expect(CLICommand.parse(["-psn_0_12345"]) == .app)
        #expect(CLICommand.parse(["-NSDocumentRevisionsDebugMode", "YES"]) == .app)
    }

    @Test func commands() {
        #expect(CLICommand.parse(["--list-hosts"]) == .command(.listHosts))
        #expect(CLICommand.parse(["--help"]) == .command(.help))
        #expect(CLICommand.parse(["-h"]) == .command(.help))
        #expect(CLICommand.parse(["--remove-host", "Build VM"]) == .command(.removeHost("Build VM")))
        #expect(CLICommand.parse(["--remove-host=Build VM"]) == .command(.removeHost("Build VM")))
        let added = HostEntry(name: "Build VM", ssh: "build-vm")
        #expect(CLICommand.parse(["--add-host", "Build VM=build-vm"]) == .command(.addHost(added)))
        #expect(CLICommand.parse(["--add-host=Build VM=build-vm"]) == .command(.addHost(added)))
    }

    @Test func fleetbarCommandLinesGoToTheAgentsCLI() {
        #expect(CLICommand.parse(["status", "--json"]) == .command(.fleet(["status", "--json"])))
        #expect(CLICommand.parse(["pick", "--cores", "4"]) == .command(.fleet(["pick", "--cores", "4"])))
        #expect(CLICommand.parse(["hosts"]) == .command(.fleet(["hosts"])))
        #expect(CLICommand.parse(["doctor"]) == .command(.fleet(["doctor"])))
        #expect(CLICommand.parse(["help"]) == .command(.fleet(["help"])))
        // Started as fleetbar, everything is the agents' CLI, a bare call too.
        #expect(CLICommand.parse([], invokedAs: "/Users/me/.local/bin/fleetbar") == .command(.fleet([])))
        #expect(CLICommand.parse(["--version"], invokedAs: "fleetbar") == .command(.fleet(["--version"])))
        // The app's own name with no flags still starts the app.
        #expect(CLICommand.parse([], invokedAs: "/Applications/FleetBar.app/Contents/MacOS/FleetBar") == .app)
        // The old flag says where it went.
        #expect(CLICommand.parse(["--json"]) == .invalid("--json is now `status --json`"))
    }

    @Test func benchTakesThePopoverStateAndSeconds() {
        #expect(CLICommand.parse(["--bench", "open", "90"]) == .command(.bench(.open, seconds: 90)))
        #expect(CLICommand.parse(["--bench", "closed", "1"]) == .command(.bench(.closed, seconds: 1)))
        #expect(CLICommand.parse(["--bench=closed", "86400"]) == .command(.bench(.closed, seconds: 86_400)))
        #expect(CLICommand.parse(["--bench", "detail", "90", "--host", "This Mac"]) == .command(.bench(.detail(host: "This Mac"), seconds: 90)))
        #expect(CLICommand.parse(["--bench", "detail", "90", "--host=Build VM"]) == .command(.bench(.detail(host: "Build VM"), seconds: 90)))
        #expect(CLICommand.parse(["--bench", "open", "90", "--no-agent"]) == .command(.bench(.open, seconds: 90, agents: false)))
        #expect(CLICommand.parse(["--bench", "detail", "90", "--host", "Build VM", "--no-agent"]) == .command(.bench(.detail(host: "Build VM"), seconds: 90, agents: false)))
        #expect(CLICommand.parse(["--bench", "open", "90", "--no-agent", "x"]) == .invalid("unexpected argument x"))
        #expect(CLICommand.parse(["--render-screenshots", "/tmp/shots"]) == .command(.renderScreenshots("/tmp/shots")))
        #expect(CLICommand.parse(["--check-windows", "/tmp/check"]) == .command(.checkWindows("/tmp/check", popoverOnly: false)))
        #expect(CLICommand.parse(["--check-windows", "/tmp/check", "--popover-only"]) == .command(.checkWindows("/tmp/check", popoverOnly: true)))
        #expect(CLICommand.parse(["--check-windows", "/tmp/check", "--pane", "network"]) == .command(.checkWindows("/tmp/check", popoverOnly: false, pane: "network")))
        #expect(CLICommand.parse(["--check-windows", "/tmp/check", "--pane=cpu"]) == .command(.checkWindows("/tmp/check", popoverOnly: false, pane: "cpu")))
    }

    @Test(arguments: [
        ["--bogus"], ["--json"], ["--json=1"], ["--add-host"], ["--add-host", "no-equals"],
        ["--add-host", "x=-oProxyCommand=evil"], ["--remove-host"], ["--list-hosts", "--json"],
        ["--bench"], ["--bench", "open"], ["--bench", "half", "90"], ["--bench", "90", "open"],
        ["--bench", "open", "0"], ["--bench", "open", "-5"], ["--bench", "open", "1.5"],
        ["--bench", "open", "86401"], ["--bench", "open", "90", "extra"],
        ["--bench", "detail", "90"], ["--bench", "detail", "90", "--host"], ["--bench", "detail", "90", "--hots", "x"],
        ["--bench", "detail", "90", "--host="], ["--bench", "open", "90", "--host", "x"],
        ["--render-screenshots"], ["--render-screenshots", "a", "b"], ["--check-windows"],
        ["--check-windows", "--popover-only"], ["--check-windows", "a", "b"], ["--check-windows", "a", "--popover-only", "x"],
        ["--check-windows", "a", "--pane"], ["--check-windows", "a", "--pane", "fans"], ["--check-windows", "a", "--pane="],
        ["--check-windows", "a", "--popover-only", "--pane", "cpu"], ["--check-windows", "a", "--pane", "cpu", "--popover-only"],
    ])
    func mistakesAreReportedNotIgnored(arguments: [String]) {
        guard case .invalid = CLICommand.parse(arguments) else {
            Issue.record("\(arguments) should be invalid")
            return
        }
    }
}
