import FilaBackendKit
import FilaBackendUI
import Foundation

@MainActor
enum SystemCapabilities {
    static var applications: (any ApplicationCapability)? {
        BackendComposition.registry.provider((any ApplicationCapability).self)
    }

    static var applicationArtwork: (any ApplicationArtwork)? {
        BackendComposition.registry.provider((any ApplicationArtwork).self)
    }

    static var showsApplications: Bool { applications?.isEnabled ?? false }
    static var runsPrograms: Bool { FileSession.shared.hello?.isPrivileged == true }
}
