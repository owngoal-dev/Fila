import FilaCore
import Foundation

@objc(FilaPrivilegedModule)
public final class FilaPrivilegedModule: NSObject, BackendModule {
    override public required init() {
        super.init()
    }

    public func register(with registration: BackendRegistration) throws {
        try registration.provide(PrivilegedFileAccess.self, DaemonLink() as any PrivilegedFileAccess)
        if LocalFileService.processReach == .user, let bundleIdentifier = Bundle.main.bundleIdentifier {
            NetworkAccess.allow(bundleIdentifier: bundleIdentifier)
        }
    }
}
