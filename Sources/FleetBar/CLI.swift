import Foundation
import FleetBarCore

/// The agent-facing commands. Output is plain text or JSON on stdout,
/// errors go to stderr, and the exit status says whether it worked.
enum CLI {
    static func run(_ command: CLICommand) async -> Int32 {
        let store = HostStore()
        do {
            switch command {
            case .help:
                print(CLICommand.usage)
            case .listHosts:
                for host in try store.load() {
                    print("\(host.name)\t\(host.ssh.map { "ssh:\($0)" } ?? "local")")
                }
            case let .addHost(host):
                let hosts = try store.load()
                let existed = hosts.contains { $0.name == host.name }
                try store.save(HostList.adding(host, to: hosts))
                print("\(existed ? "Updated" : "Added") \(host.name) (ssh:\(host.ssh ?? "")) in \(store.url.path)")
            case let .removeHost(name):
                try store.save(HostList.removing(named: name, from: store.load()))
                print("Removed \(name) from \(store.url.path)")
            case let .status(options):
                return emit(await FleetCLI.status(options, context: fleetContext))
            case let .pick(options):
                return emit(await FleetCLI.pick(options, context: fleetContext))
            case let .bench(mode, seconds, agents):
                return await Bench.run(mode: mode, seconds: seconds, agents: agents)
            case .renderScreenshots, .checkWindows:
                preconditionFailure("main.swift runs these on the main thread")
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data("FleetBar: \(store.url.path): \(describeHostsError(error))\n".utf8))
            return 1
        }
    }
}

extension CLI {
    /// The running app over its socket, or one sampling of the CLI's own
    /// (MachineStatus over ssh, as the app reads a server without its
    /// agent) when the app is not running.
    static var fleetContext: FleetCLI.Context {
        FleetCLI.Context(
            hosts: { try HostStore().load() },
            oneshot: { hosts, processes, maxAge in
                let controlDirectory = CommandRunner.prepareControlDirectory()
                let results = await OneshotSampler.sample(hosts) { host in
                    HostSamplers.make(for: host, controlDirectory: controlDirectory)
                }
                return OneshotSampler.snapshot(hosts, results: results, now: Date(), maxAge: maxAge, processes: processes)
            }
        )
    }

    static func emit(_ output: CLIOutput) -> Int32 {
        if !output.stdout.isEmpty { FileHandle.standardOutput.write(Data(output.stdout.utf8)) }
        if !output.stderr.isEmpty { FileHandle.standardError.write(Data(output.stderr.utf8)) }
        return output.status
    }
}
