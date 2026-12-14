import Darwin
import FilaProtocol
import Foundation
import XPC

/// Verifies connecting XPC peers via kernel-supplied audit tokens, entitlements, and executable ownership.
final class PeerAuthenticator {
    private static let requiredEntitlements = [
        FilaProtocol.clientEntitlement,
        "platform-application",
        "com.apple.private.security.no-sandbox",
    ]
    private static let mobileUserIdentifier: UInt32 = 501

    private lazy var clientPaths = FilaProtocol.clientPaths.compactMap { filaCanonicalPath(InstallRoot.current + $0) }

    func authenticate(_ connection: xpc_connection_t) -> Int32? {
        var token = audit_token_t()
        filaXPCConnectionGetAuditToken(connection, &token)
        let pid = Int32(bitPattern: token.val.5)
        let effectiveUserIdentifier = token.val.1

        guard pid > 1,
              effectiveUserIdentifier == 0 || effectiveUserIdentifier == Self.mobileUserIdentifier,
              hasRequiredEntitlements(token: &token),
              let clientPath = filaProcessPath(pid: pid),
              clientPaths.contains(clientPath),
              isTrustedExecutable(clientPath) else { return nil }
        return pid
    }

    private func hasRequiredEntitlements(token: inout audit_token_t) -> Bool {
        Self.requiredEntitlements.allSatisfy { entitlement in
            let value = entitlement.withCString { filaXPCCopyEntitlement($0, &token) }
            return value.map { xpc_get_type($0) == FilaXPC.typeBool && xpc_bool_get_value($0) } ?? false
        }
    }

    private func isTrustedExecutable(_ path: String) -> Bool {
        var metadata = stat()
        guard stat(path, &metadata) == 0 else { return false }
        return metadata.st_uid == 0
            && metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
            && metadata.st_mode & mode_t(S_IXUSR) != 0
            && metadata.st_mode & mode_t(S_IWGRP | S_IWOTH) == 0
    }
}
