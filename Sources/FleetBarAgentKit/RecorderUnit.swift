// The service that runs a server's recorder, as FleetBar installs it: a
// systemd user unit on Linux, a LaunchAgent on a Mac. Their text is the same
// on every host (the service manager gives the home: systemd's %h, launchd's
// $HOME for the shell), so FleetBar knows each file's SHA-256 before it
// uploads it, and the install script moves a file into place only when its
// checksum is that one. The scripts touch only fleetbar-named files: the
// unit or plist, its upload, the recorder's history folder and socket.

public enum RecorderUnit {
    public enum Platform: Sendable, Equatable {
        case linux
        case darwin

        /// From the hello line's `uname -s`; nil for a platform without a
        /// service FleetBar knows how to install.
        public init?(kernel: String) {
            switch kernel {
            case "Linux": self = .linux
            case "Darwin": self = .darwin
            default: return nil
            }
        }
    }

    public static let linuxName = "fleetbar-recorder.service"
    public static let darwinLabel = "local.fleetbar.recorder"

    /// The service file's place, relative to the home.
    public static func path(_ platform: Platform) -> String {
        switch platform {
        case .linux: ".config/systemd/user/" + linuxName
        case .darwin: "Library/LaunchAgents/" + darwinLabel + ".plist"
        }
    }

    /// The recorder's state folder, relative to the home.
    public static func stateFolder(_ platform: Platform) -> String {
        switch platform {
        case .linux: ".local/state/fleetbar"
        case .darwin: "Library/Application Support/fleetbar-agent"
        }
    }

    public static func text(_ platform: Platform) -> String {
        switch platform {
        case .linux: linux
        case .darwin: darwin
        }
    }

    /// Low priority for CPU and I/O, a small memory ceiling, no address
    /// family but its own Unix socket, restarted only after a failure. A
    /// user unit: no root, and it runs while nobody is logged in because the
    /// user lingers (FleetBar's settings say when the host does not).
    public static let linux = """
    # FleetBar's recorder: this host's readings every ten minutes, kept for
    # FleetBar while it does not read the host. FleetBar installs and removes
    # this file (its setting サーバーで記録する).
    [Unit]
    Description=FleetBar recorder

    [Service]
    ExecStart=%h/.local/bin/fleetbar-agent record
    Restart=on-failure
    RestartSec=60
    Nice=19
    IOSchedulingClass=idle
    MemoryMax=64M
    NoNewPrivileges=yes
    RestrictAddressFamilies=AF_UNIX

    [Install]
    WantedBy=default.target

    """

    /// Background process type and low-priority I/O, started at load and
    /// kept alive, at most once a minute.
    public static let darwin = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <!-- FleetBar's recorder: this host's readings every ten minutes, kept for FleetBar while it does not read the host. FleetBar installs and removes this file. -->
    <plist version="1.0">
    <dict>
    \t<key>Label</key>
    \t<string>local.fleetbar.recorder</string>
    \t<key>ProgramArguments</key>
    \t<array>
    \t\t<string>/bin/sh</string>
    \t\t<string>-c</string>
    \t\t<string>exec "$HOME/.local/bin/fleetbar-agent" record</string>
    \t</array>
    \t<key>RunAtLoad</key>
    \t<true/>
    \t<key>KeepAlive</key>
    \t<true/>
    \t<key>ProcessType</key>
    \t<string>Background</string>
    \t<key>LowPriorityIO</key>
    \t<true/>
    \t<key>Nice</key>
    \t<integer>19</integer>
    \t<key>ThrottleInterval</key>
    \t<integer>60</integer>
    </dict>
    </plist>

    """

    private static let sum = #"sum() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi 2>/dev/null | cut -d" " -f1; }; "#

    /// Installs the service file read from standard input when the one in
    /// place is not `sha256`'s (checked before it is moved into place), and
    /// starts the service; `restart` restarts a running one (its agent was
    /// replaced). Prints `active` or `inactive` last.
    public static func enableScript(_ platform: Platform, sha256: String, restart: Bool) -> String {
        let file = path(platform)
        let folder = String(file[..<file.lastIndex(of: "/")!])
        let name = String(file[file.index(after: file.lastIndex(of: "/")!)...])
        // The upload's name is this shell's own: two installs at once never
        // check or move each other's file.
        var script = sum + #"d="$HOME/\#(folder)"; f="$d/\#(name)"; t="$d/.\#(name).partial.$$"; mkdir -p "$d" || exit 1; changed=0; "#
            + #"if [ "$(sum "$f")" != "\#(sha256)" ]; then cat > "$t" || exit 1; if [ "$(sum "$t")" != "\#(sha256)" ]; then rm -f "$t"; echo checksum; exit 1; fi; mv -f "$t" "$f" || exit 1; changed=1; else cat > /dev/null; fi; "#
        switch platform {
        case .linux:
            script += #"s=\#(linuxName); [ $changed = 1 ] && systemctl --user daemon-reload; systemctl --user enable "$s" >/dev/null 2>&1; "#
                + (restart ? #"systemctl --user restart "$s"; "# : #"if [ $changed = 1 ]; then systemctl --user restart "$s"; else systemctl --user start "$s"; fi; "#)
                + #"if systemctl --user is-active --quiet "$s"; then echo active; else echo inactive; fi"#
        case .darwin:
            script += #"l=\#(darwinLabel); g="gui/$(id -u)"; launchctl print "$g" >/dev/null 2>&1 || g="user/$(id -u)"; "#
                + #"if launchctl print "$g/$l" >/dev/null 2>&1; then "#
                + #"if [ $changed = 1 ]; then launchctl bootout "$g/$l" >/dev/null 2>&1; i=0; while launchctl print "$g/$l" >/dev/null 2>&1 && [ $i -lt 20 ]; do sleep 0.25; i=$((i+1)); done; launchctl bootstrap "$g" "$f"; "#
                + (restart ? #"else launchctl kickstart -k "$g/$l"; fi; "# : #"fi; "#)
                + #"else launchctl bootstrap "$g" "$f"; fi; "#
                // launchd starts a job it loaded a moment later.
                + #"i=0; until launchctl print "$g/$l" 2>/dev/null | grep -q "state = running" || [ $i -ge 20 ]; do sleep 0.25; i=$((i+1)); done; "#
                + #"if launchctl print "$g/$l" 2>/dev/null | grep -q "state = running"; then echo active; else echo inactive; fi"#
        }
        return script
    }

    /// Stops the service, removes its file and the recorder's history and
    /// socket. Prints `removed`.
    public static func disableScript(_ platform: Platform) -> String {
        let state = stateFolder(platform)
        var script: String
        switch platform {
        case .linux:
            script = #"systemctl --user disable --now \#(linuxName) >/dev/null 2>&1; "#
                + #"rm -f "$HOME/\#(path(platform))" "$HOME/.config/systemd/user/.\#(linuxName).partial."*; systemctl --user daemon-reload >/dev/null 2>&1; "#
        case .darwin:
            script = #"g="gui/$(id -u)"; launchctl print "$g" >/dev/null 2>&1 || g="user/$(id -u)"; launchctl bootout "$g/\#(darwinLabel)" >/dev/null 2>&1; "#
                + #"rm -f "$HOME/\#(path(platform))" "$HOME/Library/LaunchAgents/.\#(darwinLabel).plist.partial."*; "#
        }
        script += #"rm -rf "$HOME/\#(state)/history"; rm -f "$HOME/\#(state)/recorder.sock" "/tmp/fleetbar-$(id -u)/recorder.sock"; rmdir "$HOME/\#(state)" 2>/dev/null; echo removed"#
        return script
    }
}
