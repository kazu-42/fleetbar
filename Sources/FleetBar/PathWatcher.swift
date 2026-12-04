import FleetBarCore
import Foundation
import Network

/// macOS's network path for the app's lifetime. NWPathMonitor calls back on
/// its own queue once when it starts and then only when the path changes:
/// nothing polls and nothing wakes the app in between. Only the status and
/// the kind of interface are kept; no network name, address or interface
/// name is read.
final class PathWatcher: @unchecked Sendable {
    private let monitor = NWPathMonitor()

    init(onChange: @escaping @Sendable (PathState, Date) -> Void) {
        monitor.pathUpdateHandler = { path in
            onChange(Self.state(of: path), Date())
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
