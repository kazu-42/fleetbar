import Foundation
import FleetBarCore

// The CLI flags print and exit without ever creating NSApplication, so
// agents can call the binary from a shell; without them the menu bar app
// starts.
switch CLICommand.parse(Array(CommandLine.arguments.dropFirst())) {
case .app:
    FleetBarApp.main()
case let .invalid(message):
    FileHandle.standardError.write(Data("FleetBar: \(message)\n\n\(CLICommand.usage)\n".utf8))
    exit(2)
case let .command(command):
    Task {
        exit(await CLI.run(command))
    }
    dispatchMain()
}
