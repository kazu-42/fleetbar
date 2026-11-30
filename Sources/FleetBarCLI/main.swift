// fleetbar: the agents' CLI (status, pick, hosts, doctor), without the
// app's UI frameworks, so a call starts in a few milliseconds. The menu bar
// app's own binary answers the same command lines.
import FleetBarCore
import Foundation

let output = await FleetCLI.run(Array(CommandLine.arguments.dropFirst()), context: .standard)
if !output.stdout.isEmpty { FileHandle.standardOutput.write(Data(output.stdout.utf8)) }
if !output.stderr.isEmpty { FileHandle.standardError.write(Data(output.stderr.utf8)) }
exit(output.status)
