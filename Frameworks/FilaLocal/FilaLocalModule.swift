import FilaCore
import Foundation

@objc(FilaLocalModule)
public final class FilaLocalModule: NSObject, BackendModule {
    override public required init() {
        super.init()
    }

    public func register(with registration: BackendRegistration) throws {
        registration.backends { resolver in
            let host = resolver.host
            let environment = LocalFileBackend.Environment(inboxDirectory: host.inboxDirectory)
            let privileged = resolver.provider(PrivilegedFileAccess.self)
            if LocalFileService.processReach == .container {
                if privileged != nil {
                    FilaLog.warning("local: the process is sandboxed; the privileged module is registered but out of reach and is not used")
                }
                let container = UserDefaultsStorage<LocalFilePreferences>(defaults: host.defaults, key: "wiki.qaq.fila.local.container")
                return [SandboxedLocalFileBackend(storage: container, environment: environment)]
            }
            let fullRoot = LocalPreferencesDefaults(defaults: host.defaults)
            let access: any LocalFileAccess = if let privileged { privileged } else { LocalFileService() }
            return [LocalFileBackend(access: access, storage: fullRoot, environment: environment)]
        }
    }
}
