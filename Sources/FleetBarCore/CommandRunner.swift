import Foundation
import MachineStatus

/// Builds the runners `ServerStatusSampler` calls: `/bin/sh -c` for this
/// Mac and `/usr/bin/ssh <alias>` for everything else. The sampler's
/// commands arrive already wrapped as `/bin/sh -c '…'`, so they work under
/// any login shell on the other end.
public enum CommandRunner {
    /// Bounds every command, so a hung probe or a dead link costs one round.
    public static let timeout: TimeInterval = 10

    public static func runner(for host: HostEntry, controlDirectory: URL?) -> ServerStatusSampler.Runner {
        guard let alias = host.ssh else { return local() }
        return ssh(alias: alias, controlPath: controlDirectory.flatMap(controlPath(in:)))
    }

    public static func local() -> ServerStatusSampler.Runner {
        { command in
            await ProcessRunner.run("/bin/sh", arguments: ["-c", command], timeout: timeout)
        }
    }

    public static func ssh(alias: String, controlPath: String?) -> ServerStatusSampler.Runner {
        let arguments = sshArguments(alias: alias, controlPath: controlPath)
        return { command in
            await ProcessRunner.run("/usr/bin/ssh", arguments: arguments + [command], timeout: timeout)
        }
    }

    /// Options that keep ssh quiet and non-interactive. Keys, users, jump
    /// hosts and host keys all come from the alias in ~/.ssh/config; host
    /// key checking stays whatever that file says, so an unknown or changed
    /// key fails the round instead of being accepted. One master connection
    /// per host is shared by every round for five minutes after its last
    /// use. `--` keeps the alias from ever being read as an option.
    public static func sshArguments(alias: String, controlPath: String?) -> [String] {
        var arguments = [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=5",
            "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=2",
        ]
        if let controlPath {
            arguments += [
                "-o", "ControlMaster=auto",
                "-o", "ControlPath=\(controlPath)",
                "-o", "ControlPersist=300",
            ]
        }
        arguments += ["-o", "LogLevel=ERROR", "--", alias]
        return arguments
    }

    /// ~/Library/Caches/FleetBar, where the master connections' sockets live.
    public static var defaultControlDirectory: URL {
        URL.cachesDirectory.appending(path: "FleetBar", directoryHint: .isDirectory)
    }

    /// `<directory>/cm-%C`, or nil when the socket path would not fit: a
    /// Unix socket path holds at most 103 bytes, ssh expands `%C` to 40 hex
    /// digits and binds a temporary name 17 bytes longer before renaming
    /// it. Without a control path every round opens its own connection,
    /// which is slower but still works.
    public static func controlPath(in directory: URL) -> String? {
        let path = directory.path(percentEncoded: false)
        let prefix = path.hasSuffix("/") ? path + "cm-" : path + "/cm-"
        let expandedLength = prefix.utf8.count + 40 + 17
        guard expandedLength <= 103, !prefix.contains(where: { $0.isWhitespace || $0 == "%" }) else {
            return nil
        }
        return prefix + "%C"
    }

    /// Creates the socket directory, readable by this user only. nil when
    /// that fails; ssh then runs without connection sharing.
    public static func prepareControlDirectory(_ directory: URL = defaultControlDirectory) -> URL? {
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            return directory
        } catch {
            ProcessRunner.logger.error("Could not create \(directory.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
