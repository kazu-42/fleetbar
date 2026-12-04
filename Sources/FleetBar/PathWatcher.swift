import FleetBarCore
import Foundation
import Network

/// macOS's network path for the app's lifetime. NWPathMonitor calls back on
/// its own queue when it starts and then whenever anything about the path
/// changes (a route, DNS, another interface), mostly with the same status
/// and kind of interface: 7 to 11 times in 2 to 4 minutes on the Mac it was
/// measured on. Only a change of those two is passed on; the rest end on
/// that queue, so the main thread wakes only for a change. Nothing polls.
/// Only the status and the kind of interface are kept; no network name,
/// address or interface name is read.
final class PathWatcher: @unchecked Sendable {
    private let monitor = NWPathMonitor()

    init(onChange: @escaping @Sendable (PathState, Date) -> Void) {
        let last = LastPath()
        monitor.pathUpdateHandler = { path in
            let state = Self.state(of: path)
            guard state != last.state else { return }
            last.state = state
            onChange(state, Date())
        }
        monitor.start(queue: DispatchQueue(label: "local.fleetbar.path", qos: .utility))
    }

    deinit {
        monitor.cancel()
    }

    static func state(of path: NWPath) -> PathState {
        let status: PathState.Status = switch path.status {
        case .satisfied: .satisfied
        case .requiresConnection: .requiresConnection
        case .unsatisfied: .unsatisfied
        @unknown default: .unsatisfied
        }
        let interface: PathState.Interface? = if path.usesInterfaceType(.wifi) {
            .wifi
        } else if path.usesInterfaceType(.wiredEthernet) {
            .wiredEthernet
        } else if path.usesInterfaceType(.cellular) {
            .cellular
        } else if path.usesInterfaceType(.other) {
            .other
        } else {
            nil
        }
        return PathState(status: status, interface: interface)
    }
}

/// The path PathWatcher last passed on, read and written only on the
/// monitor's serial queue.
private final class LastPath: @unchecked Sendable {
    var state: PathState?
}
