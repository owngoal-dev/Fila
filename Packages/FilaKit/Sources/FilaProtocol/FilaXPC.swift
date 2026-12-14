#if canImport(XPC)
    import CFilaXPC
    import Dispatch
    import XPC

    @_silgen_name("xpc_connection_create_mach_service")
    public func filaCreateMachServiceConnection(
        _ name: UnsafePointer<CChar>,
        _ targetQueue: DispatchQueue?,
        _ flags: UInt64,
    ) -> xpc_connection_t?

    public enum FilaXPCFlag {
        public static let client: UInt64 = 0
        public static let listener: UInt64 = 1 // XPC_CONNECTION_MACH_SERVICE_LISTENER
    }

    /// Reads XPC constants via `CFilaXPC` to avoid non-weakly linking `/usr/lib/swift/libswiftXPC.dylib` (absent on iOS 15).
    public enum FilaXPC {
        public static var typeArray: xpc_type_t { fila_xpc_type_array() }
        public static var typeBool: xpc_type_t { fila_xpc_type_bool() }
        public static var typeConnection: xpc_type_t { fila_xpc_type_connection() }
        public static var typeDictionary: xpc_type_t { fila_xpc_type_dictionary() }
        public static var typeDouble: xpc_type_t { fila_xpc_type_double() }
        public static var typeUInt64: xpc_type_t { fila_xpc_type_uint64() }
        public static var arrayAppend: Int { fila_xpc_array_append() }
        public static var errorConnectionInterrupted: xpc_object_t { fila_xpc_error_connection_interrupted() }
        public static var errorConnectionInvalid: xpc_object_t { fila_xpc_error_connection_invalid() }
    }
#endif
