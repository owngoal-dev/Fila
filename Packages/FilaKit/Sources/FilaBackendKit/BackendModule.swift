import Foundation

public protocol BackendModule: NSObject {
    init()
    @MainActor func register(with registration: BackendRegistration) throws
}

@MainActor
public protocol BackendHost: AnyObject {
    func log(_ message: String)
    func warn(_ message: String)
    var defaults: UserDefaults { get }
    var inboxDirectory: String? { get }
    var credentials: any CredentialStore { get }
    func addBackend(_ backend: any Backend, screen: @escaping @MainActor (BackendLocation) -> AnyObject?) throws
    func removeBackend(_ id: BackendID)
}

@MainActor
public final class BackendRegistration {
    public let module: BackendModuleIdentity
    public let host: any BackendHost

    var providers: [ObjectIdentifier: (name: String, value: Any)] = [:]
    var backendFactories: [BackendFactory] = []
    var routes: [BackendID: ScreenRoute] = [:]
    var connectionSetups: [BackendConnectionSetup] = []

    init(module: BackendModuleIdentity, host: any BackendHost) {
        self.module = module
        self.host = host
    }

    public func provide<Provider>(_ type: Provider.Type, _ provider: Provider) throws {
        let key = ObjectIdentifier(type)
        let name = String(describing: type)
        guard providers[key] == nil else { throw BackendModuleError.duplicateProvider(name) }
        providers[key] = (name, provider)
    }

    public func backends(_ make: @escaping @MainActor (BackendResolver) throws -> [any Backend]) {
        backendFactories.append(BackendFactory(module: module, make: make))
    }

    public func route(_ backend: BackendID, _ make: @escaping @MainActor (BackendLocation) -> AnyObject?) throws {
        guard routes[backend] == nil else { throw BackendModuleError.duplicateRoute(backend.rawValue) }
        routes[backend] = ScreenRoute(module: module, make: make)
    }

    public func connectionSetup(
        title: String,
        listTitle: String,
        owns: @escaping @MainActor (BackendID) -> Bool,
        makeScreen: @escaping @MainActor (BackendID?) -> AnyObject?,
        remove: @escaping @MainActor (BackendID) throws -> Void,
    ) {
        connectionSetups.append(BackendConnectionSetup(
            module: module, title: title, listTitle: listTitle, owns: owns, makeScreen: makeScreen, remove: remove,
        ))
    }
}

struct ScreenRoute {
    let module: BackendModuleIdentity?
    let make: @MainActor (BackendLocation) -> AnyObject?
}

public struct BackendConnectionSetup {
    public let module: BackendModuleIdentity
    public let title: String
    public let listTitle: String
    public let owns: @MainActor (BackendID) -> Bool
    public let makeScreen: @MainActor (BackendID?) -> AnyObject?
    public let remove: @MainActor (BackendID) throws -> Void
}

@MainActor
public struct BackendResolver {
    public let host: any BackendHost
    let registry: BackendRegistry

    public func provider<Provider>(_ type: Provider.Type) -> Provider? { registry.provider(type) }
    public func backend(_ id: BackendID) -> (any Backend)? { registry.resolve(id) }
}

struct BackendFactory {
    let id = UUID()
    let module: BackendModuleIdentity
    let make: @MainActor (BackendResolver) throws -> [any Backend]
}

public struct BackendModuleIdentity: Hashable, Sendable, CustomStringConvertible {
    public let bundleIdentifier: String
    public let frameworkName: String
    public let displayNameKey: String

    public init(bundleIdentifier: String, frameworkName: String, displayNameKey: String) {
        self.bundleIdentifier = bundleIdentifier
        self.frameworkName = frameworkName
        self.displayNameKey = displayNameKey
    }

    public var entryClassName: String { frameworkName + "Module" }
    public var description: String { bundleIdentifier }
}

public enum BackendModuleError: Error, Equatable, CustomStringConvertible {
    case manifest(String)
    case schemaMismatch(Int)
    case contractMismatch(Int)
    case versionMismatch(module: String, host: String)
    case entryClassMissing(String)
    case entryClassForeign(String)
    case entryClassNotConforming(String)
    case duplicateProvider(String)
    case duplicateRoute(String)
    case duplicateModule(String)
    case registration(String)

    public var description: String {
        switch self {
        case let .manifest(reason): "manifest: \(reason)"
        case let .schemaMismatch(found): "manifest schema \(found), host reads \(FilaBackendKit.manifestSchemaVersion)"
        case let .contractMismatch(found): "contract \(found), host is \(FilaBackendKit.contractVersion)"
        case let .versionMismatch(module, host): "module version \(module) differs from host \(host)"
        case let .entryClassMissing(name): "entry class \(name) not found"
        case let .entryClassForeign(name): "entry class \(name) belongs to another bundle"
        case let .entryClassNotConforming(name): "entry class \(name) does not conform to BackendModule"
        case let .duplicateProvider(name): "provider \(name) already registered"
        case let .duplicateRoute(backend): "screen route for \(backend) already registered"
        case let .duplicateModule(identifier): "module \(identifier) already registered"
        case let .registration(reason): "registration failed: \(reason)"
        }
    }
}
