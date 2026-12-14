import Darwin
import FilaFileOps
import XPC

@_silgen_name("proc_pidpath")
func filaProcPIDPath(_ pid: Int32, _ buffer: UnsafeMutableRawPointer, _ size: UInt32) -> Int32

@_silgen_name("xpc_connection_get_audit_token")
func filaXPCConnectionGetAuditToken(_ connection: xpc_connection_t, _ token: UnsafeMutablePointer<audit_token_t>)

@_silgen_name("xpc_copy_entitlement_for_token")
func filaXPCCopyEntitlement(_ name: UnsafePointer<CChar>, _ token: UnsafeMutablePointer<audit_token_t>) -> xpc_object_t?

func filaCanonicalPath(_ path: String) -> String? {
    try? FilaPath.resolve(path)
}

func filaProcessPath(pid: Int32) -> String? {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    let length = buffer.withUnsafeMutableBytes { filaProcPIDPath(pid, $0.baseAddress!, UInt32($0.count)) }
    return length > 0 ? filaCanonicalPath(String(cString: buffer)) : nil
}
