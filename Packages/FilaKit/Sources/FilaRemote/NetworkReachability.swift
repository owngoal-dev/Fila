import Foundation
import Network

/// What the system currently lets this app reach.
public final class NetworkReachability: Sendable {
    public static let shared = NetworkReachability()

    private let monitor = NWPathMonitor()

    private init() {
        monitor.start(queue: DispatchQueue(label: "wiki.qaq.fila.reachability"))
    }

    public var isOffline: Bool { monitor.currentPath.status == .unsatisfied }

    /// The user, or a system prompt nobody has answered yet, keeps this app off the network.
    public var isDenied: Bool {
        let path = monitor.currentPath
        guard path.status == .unsatisfied else { return false }
        switch path.unsatisfiedReason {
        case .cellularDenied, .wifiDenied: return true
        default: return false
        }
    }
}
