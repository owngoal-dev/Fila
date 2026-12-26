/// An error that can mean the server was never reached, so the app can explain a denied network instead.
public protocol ConnectivityFailure: Error {
    var isConnectivityFailure: Bool { get }
}
