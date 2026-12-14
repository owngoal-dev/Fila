import Foundation

public struct FolderDecoration: Sendable, Hashable {
    public let name: String
    public let detail: String?
    public let applicationIdentifier: String?

    public init(name: String, detail: String?, applicationIdentifier: String?) {
        self.name = name
        self.detail = detail
        self.applicationIdentifier = applicationIdentifier
    }
}

public struct ApplicationLocation: Sendable, Hashable {
    public let name: String
    public let bundleIdentifier: String
    public let bundlePath: String
    public let dataPath: String?

    public init(name: String, bundleIdentifier: String, bundlePath: String, dataPath: String?) {
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.bundlePath = bundlePath
        self.dataPath = dataPath
    }
}

public struct PackageManifest: Sendable, Hashable {
    public let bundleIdentifier: String
    public let displayName: String

    public init(bundleIdentifier: String, displayName: String) {
        self.bundleIdentifier = bundleIdentifier
        self.displayName = displayName
    }
}

public enum InstallOutcome: Sendable, Equatable {
    case installed
    case failed(domain: String, code: Int, message: String)
    case unsupported(String)
    case timedOut

    public var isSignatureRefusal: Bool {
        guard case let .failed(domain, code, message) = self else { return false }
        return (domain == "MIInstallerErrorDomain" && code == 13)
            || message.contains("0xe800801c") || message.contains("0xe8008015")
            || message.contains("code signature")
    }
}

@MainActor
public protocol ApplicationCapability: AnyObject {
    var isEnabled: Bool { get }
    func locate(bundleIdentifier: String) async -> ApplicationLocation?
    func decorations(in directory: String, entries: [(name: String, isDirectory: Bool)]) async -> [String: FolderDecoration]
    func decorationLookup() async -> (String) -> FolderDecoration?
    func manifest(ofPackageAt url: URL) async throws -> PackageManifest
    func install(packageAt url: URL) async -> InstallOutcome
}
