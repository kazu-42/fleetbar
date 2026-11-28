import AppKit
import FleetBarCore

/// Feeds the model the system events that change the refresh policy:
/// displays and the Mac going to sleep, fast user switching, Low Power
/// Mode. Lives as long as the app.
@MainActor
final class SystemEvents {
    private var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []

    init(model: MonitorModel) {
        let workspace = NSWorkspace.shared.notificationCenter
        let pauses: [(Notification.Name, MonitorModel.PauseReason, Bool)] = [
            (NSWorkspace.screensDidSleepNotification, .displaysAsleep, true),
            (NSWorkspace.screensDidWakeNotification, .displaysAsleep, false),
            (NSWorkspace.sessionDidResignActiveNotification, .sessionInactive, true),
            (NSWorkspace.sessionDidBecomeActiveNotification, .sessionInactive, false),
            (NSWorkspace.willSleepNotification, .systemAsleep, true),
            (NSWorkspace.didWakeNotification, .systemAsleep, false),
        ]
        for (name, reason, paused) in pauses {
            observe(workspace, name) { [weak model] in
                model?.setPaused(reason, paused)
            }
        }
        observe(NotificationCenter.default, .NSProcessInfoPowerStateDidChange) { [weak model] in
            model?.setLowPowerMode(ProcessInfo.processInfo.isLowPowerModeEnabled)
        }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ action: @escaping @MainActor @Sendable () -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated(action)
        }
        observers.append((center, token))
    }
}

/// Calls back on the main queue when entries of a directory change.
/// Event-driven (kqueue), so it costs nothing while nothing changes.
final class DirectoryWatcher {
    private let source: any DispatchSourceFileSystemObject

    init?(directory: URL, onChange: @escaping @MainActor @Sendable () -> Void) {
        let descriptor = open(directory.path, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete],
            queue: .main
        )
        source.setEventHandler {
            MainActor.assumeIsolated(onChange)
        }
        source.setCancelHandler {
            close(descriptor)
        }
        source.resume()
    }

    deinit {
        source.cancel()
    }
}
