#if canImport(XPC)
    import FilaProtocol
    import XPC

    public extension FilaLog {
        static func requestPath(_ message: xpc_object_t) -> String {
            let source = xpc_dictionary_get_string(message, FilaWireKey.path).map { String(cString: $0) }
            let destination = xpc_dictionary_get_string(message, FilaWireKey.destination).map { String(cString: $0) }
            switch (source, destination) {
            case let (path?, nil), let (nil, path?): return path
            case let (from?, to?): return "\(from) → \(to)"
            case (nil, nil): return "-"
            }
        }
    }

    public extension FilaLog.Record {
        private enum Key {
            static let sequence = "q"
            static let time = "t"
            static let level = "v"
            static let source = "s"
            static let message = "m"
        }

        static func encodeRequest(
            since sequence: UInt64,
            level: FilaLog.Level,
            instance: String? = nil,
            into request: xpc_object_t,
        ) {
            xpc_dictionary_set_uint64(request, FilaWireKey.logCursor, sequence)
            xpc_dictionary_set_uint64(request, FilaWireKey.logLevel, UInt64(level.rawValue))
            if let instance {
                xpc_dictionary_set_string(request, FilaWireKey.logInstance, instance)
            }
        }

        static func decodeRequest(_ request: xpc_object_t) -> (sequence: UInt64, level: FilaLog.Level?) {
            let level = xpc_dictionary_get_value(request, FilaWireKey.logLevel).flatMap { _ in
                FilaLog.Level(rawValue: UInt8(truncatingIfNeeded: xpc_dictionary_get_uint64(request, FilaWireKey.logLevel)))
            }
            if let instance = xpc_dictionary_get_string(request, FilaWireKey.logInstance),
               String(cString: instance) != FilaLog.instance
            {
                return (0, level)
            }
            return (xpc_dictionary_get_uint64(request, FilaWireKey.logCursor), level)
        }

        static func encodeReply(
            _ records: [FilaLog.Record],
            dropped: UInt64,
            instance: String = FilaLog.instance,
            into reply: xpc_object_t,
        ) {
            let array = xpc_array_create(nil, 0)
            for record in records {
                let entry = xpc_dictionary_create(nil, nil, 0)
                xpc_dictionary_set_uint64(entry, Key.sequence, record.sequence)
                xpc_dictionary_set_double(entry, Key.time, record.time)
                xpc_dictionary_set_uint64(entry, Key.level, UInt64(record.level.rawValue))
                xpc_dictionary_set_uint64(entry, Key.source, UInt64(record.source.rawValue))
                xpc_dictionary_set_string(entry, Key.message, record.message)
                xpc_array_set_value(array, FilaXPC.arrayAppend, entry)
            }
            xpc_dictionary_set_value(reply, FilaWireKey.logRecords, array)
            xpc_dictionary_set_uint64(reply, FilaWireKey.logDropped, dropped)
            xpc_dictionary_set_string(reply, FilaWireKey.logInstance, instance)
        }

        static func decodeReply(_ reply: xpc_object_t) -> (records: [FilaLog.Record], dropped: UInt64, instance: String?) {
            var records: [FilaLog.Record] = []
            if let array = xpc_dictionary_get_array(reply, FilaWireKey.logRecords) {
                records.reserveCapacity(xpc_array_get_count(array))
                for index in 0 ..< xpc_array_get_count(array) {
                    let entry = xpc_array_get_value(array, index)
                    // libxpc aborts on dictionary accessors for non-dictionaries.
                    guard xpc_get_type(entry) == FilaXPC.typeDictionary,
                          let message = xpc_dictionary_get_string(entry, Key.message) else { continue }
                    records.append(FilaLog.Record(
                        sequence: xpc_dictionary_get_uint64(entry, Key.sequence),
                        time: xpc_dictionary_get_double(entry, Key.time),
                        level: FilaLog.Level(rawValue: UInt8(truncatingIfNeeded: xpc_dictionary_get_uint64(entry, Key.level))) ?? .info,
                        source: FilaLog.Source(rawValue: UInt8(truncatingIfNeeded: xpc_dictionary_get_uint64(entry, Key.source))) ?? .daemon,
                        message: String(cString: message),
                    ))
                }
            }
            return (
                records,
                xpc_dictionary_get_uint64(reply, FilaWireKey.logDropped),
                xpc_dictionary_get_string(reply, FilaWireKey.logInstance).map { String(cString: $0) },
            )
        }
    }
#endif
