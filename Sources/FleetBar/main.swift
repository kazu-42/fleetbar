import Foundation
import FleetBarCore

// The CLI flags print and exit without ever creating NSApplication, so
// agents can call the binary from a shell; without them the menu bar app
// starts.
switch CLICommand.parse(Array(CommandLine.arguments.dropFirst()), invokedAs: CommandLine.arguments.first) {
case .app:
    FleetBarApp.main()
case let .invalid(message):
    // Short, for an agent reading it: the mistake and where the usage is.
    FileHandle.standardError.write(Data("fleetbar: \(message)\nfleetbar --help prints the usage.\n".utf8))
    exit(2)
case let .command(.checkWindows(directory, popoverOnly, pane)):
    // The real app, which then checks its own windows and exits.
    WindowCheck.directory = URL(fileURLWithPath: directory, isDirectory: true)
    WindowCheck.popoverOnly = popoverOnly
    WindowCheck.pane = pane.flatMap(StatsModule.init(rawValue:))
    FleetBarApp.main()
case let .command(.renderScreenshots(directory)):
    // AppKit draws only on the real main thread, which dispatchMain below
    // gives up (it exits the thread and serves the main queue elsewhere).
    exit(Screenshots.render(to: URL(fileURLWithPath: directory, isDirectory: true)))
case let .command(command):
    Task {
        exit(await CLI.run(command))
    }
    dispatchMain()
}
