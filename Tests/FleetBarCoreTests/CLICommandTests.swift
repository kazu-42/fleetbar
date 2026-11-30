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

    @Test func statusTakesItsFlagsInAnyOrder() {
        #expect(CLICommand.parse(["status"]) == .command(.status(StatusOptions())))
        #expect(CLICommand.parse(["status", "--json", "--procs"]) == .command(.status(StatusOptions(json: true, processes: true))))
        #expect(CLICommand.parse(["status", "--host", "Build VM", "--host=studio-mac", "--refresh"]) == .command(.status(StatusOptions(hosts: ["Build VM", "studio-mac"], refresh: true))))
        #expect(CLICommand.parse(["status", "--max-age", "30"]) == .command(.status(StatusOptions(maxAge: 30))))
        #expect(CLICommand.parse(["status", "--max-age=0"]) == .command(.status(StatusOptions(maxAge: 0))))
        #expect(CLICommand.parse(["status", "--help"]) == .command(.help))
    }

    @Test func pickTakesRequirementsAndNames() {
        let options = PickOptions(json: true, requirements: PlacementRequirements(cores: 4, memoryBytes: 8 << 30, diskBytes: 20 << 30, only: ["A", "B"], exclude: ["C", "D"]))
        #expect(CLICommand.parse(["pick", "--json", "--cores", "4", "--memory", "8G", "--disk=20GiB", "--only", "A,B", "--exclude", "C", "--exclude=D"]) == .command(.pick(options)))
        #expect(CLICommand.parse(["pick"]) == .command(.pick(PickOptions())))
        #expect(CLICommand.parse(["pick", "--cores", "0.5", "--refresh", "--max-age", "60"]) == .command(.pick(PickOptions(requirements: PlacementRequirements(cores: 0.5), refresh: true, maxAge: 60))))
    }

    @Test func asFleetbarTheBinaryNeverStartsTheApp() {
        #expect(CLICommand.parse([], invokedAs: "/Users/me/.local/bin/fleetbar") == .command(.help))
        #expect(CLICommand.parse(["help"], invokedAs: "fleetbar") == .command(.help))
        #expect(CLICommand.parse(["--list-hosts"], invokedAs: "fleetbar") == .command(.listHosts))
        #expect(CLICommand.parse(["stats"], invokedAs: "fleetbar") == .invalid("unknown command stats"))
        #expect(CLICommand.parse(["status"], invokedAs: "/Applications/FleetBar.app/Contents/MacOS/FleetBar") == .command(.status(StatusOptions())))
        // The app's own name with no flags still starts the app.
        #expect(CLICommand.parse([], invokedAs: "/Applications/FleetBar.app/Contents/MacOS/FleetBar") == .app)
        // The old flag says where it went.
        #expect(CLICommand.parse(["--json"]) == .invalid("--json is now `status --json`"))
    }

    @Test(arguments: [
        ["status", "--bogus"], ["status", "extra"], ["status", "--host"], ["status", "--host", "--json"], ["status", "--host="],
        ["status", "--max-age"], ["status", "--max-age", "-1"], ["status", "--max-age", "86401"], ["status", "--max-age", "soon"],
        ["status", "--json=1"], ["status", "--procs=yes"],
        ["pick", "--cores"], ["pick", "--cores", "0"], ["pick", "--cores", "-2"], ["pick", "--cores", "many"],
        ["pick", "--memory"], ["pick", "--memory", "8X"], ["pick", "--memory", "0"], ["pick", "--disk", "G"],
        ["pick", "--only"], ["pick", "--only", "A,,B"], ["pick", "--only", ","], ["pick", "--exclude"],
        ["pick", "--host", "A"], ["pick", "extra"],
    ])
    func statusAndPickMistakesAreUsageErrors(arguments: [String]) {
        guard case .invalid = CLICommand.parse(arguments) else {
            Issue.record("\(arguments) should be invalid")
            return
        }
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
    ])
    func mistakesAreReportedNotIgnored(arguments: [String]) {
        guard case .invalid = CLICommand.parse(arguments) else {
            Issue.record("\(arguments) should be invalid")
            return
        }
    }
}
