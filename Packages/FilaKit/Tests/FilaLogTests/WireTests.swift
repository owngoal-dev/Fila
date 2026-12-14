#if canImport(XPC)
    @testable import FilaLog
    @testable import FilaProtocol
    import Foundation
    import Testing
    import XPC

    @Suite("Log on the wire")
    struct LogWireTests {
        @Test
        func `A poll carries its cursor and the level the daemon should capture at`() {
            let request = xpc_dictionary_create(nil, nil, 0)
            FilaLog.Record.encodeRequest(since: 4211, level: .verbose, into: request)
            let decoded = FilaLog.Record.decodeRequest(request)
            #expect(decoded.sequence == 4211 && decoded.level == .verbose)
        }

        @Test
        func `A poll with no level named leaves the daemon's alone`() {
            let request = xpc_dictionary_create(nil, nil, 0)
            xpc_dictionary_set_uint64(request, FilaWireKey.logCursor, 7)
            let decoded = FilaLog.Record.decodeRequest(request)
            #expect(decoded.sequence == 7 && decoded.level == nil)
        }

        @Test
        func `A cursor from a daemon that has since been replaced counts from the start`() {
            let stale = xpc_dictionary_create(nil, nil, 0)
            FilaLog.Record.encodeRequest(since: 900, level: .info, instance: "an earlier filad", into: stale)
            #expect(FilaLog.Record.decodeRequest(stale).sequence == 0)

            let current = xpc_dictionary_create(nil, nil, 0)
            FilaLog.Record.encodeRequest(since: 900, level: .info, instance: FilaLog.instance, into: current)
            #expect(FilaLog.Record.decodeRequest(current).sequence == 900)

            let older = xpc_dictionary_create(nil, nil, 0)
            FilaLog.Record.encodeRequest(since: 900, level: .info, into: older)
            #expect(FilaLog.Record.decodeRequest(older).sequence == 900)
        }

        @Test
        func `A reply names the daemon that wrote it`() {
            let reply = xpc_dictionary_create(nil, nil, 0)
            FilaLog.Record.encodeReply([], dropped: 0, into: reply)
            #expect(FilaLog.Record.decodeReply(reply).instance == FilaLog.instance)

            let older = xpc_dictionary_create(nil, nil, 0)
            xpc_dictionary_set_uint64(older, FilaWireKey.logDropped, 3)
            let decoded = FilaLog.Record.decodeReply(older)
            #expect(decoded.instance == nil && decoded.dropped == 3)
        }

        @Test
        func `A record that is not a dictionary is skipped, not fatal`() {
            let reply = xpc_dictionary_create(nil, nil, 0)
            FilaLog.Record.encodeReply([FilaLog.Record(sequence: 1, time: 1, level: .info, source: .daemon, message: "kept")], dropped: 0, into: reply)
            xpc_array_set_string(xpc_dictionary_get_value(reply, FilaWireKey.logRecords)!, FilaXPC.arrayAppend, "not a record")
            #expect(FilaLog.Record.decodeReply(reply).records.map(\.message) == ["kept"])
        }

        @Test
        func `Records survive the round trip whole`() {
            let records = [
                FilaLog.Record(sequence: 1, time: 1_756_000_000.25, level: .verbose, source: .daemon, message: "list /"),
                FilaLog.Record(sequence: 2, time: 1_756_000_000.5, level: .error, source: .daemon, message: "unlink /private/var/mobile/Library/Preferences/x.plist failed errno 1 Operation not permitted"),
                FilaLog.Record(sequence: 3, time: 1_756_000_001, level: .warning, source: .daemon, message: "guard /"),
            ]
            let reply = xpc_dictionary_create(nil, nil, 0)
            FilaLog.Record.encodeReply(records, dropped: 812, into: reply)
            let decoded = FilaLog.Record.decodeReply(reply)
            #expect(decoded.dropped == 812 && decoded.records == records)
        }

        @Test
        func `An empty answer is an answer, not a failure`() {
            let reply = xpc_dictionary_create(nil, nil, 0)
            FilaLog.Record.encodeReply([], dropped: 0, into: reply)
            let decoded = FilaLog.Record.decodeReply(reply)
            #expect(decoded.records.isEmpty && decoded.dropped == 0)
        }

        @Test
        func `A whole ring fits in one message, so a poll is never paged`() {
            var ring = FilaLogRing(capacityBytes: FilaLog.daemonCapacityBytes)
            while ring.droppedCount == 0 { ring.append(level: .verbose, source: .daemon, message: "") }
            let records = ring.records(since: 0), reply = xpc_dictionary_create(nil, nil, 0)
            FilaLog.Record.encodeReply(records, dropped: ring.droppedCount, into: reply)
            let encoded = records.reduce(0) { $0 + $1.message.utf8.count + 64 }
            #expect(encoded < FilaProtocol.maximumMessageByteCount && FilaLog.Record.decodeReply(reply).records.count == records.count)
        }

        @Test
        func `The operation and the reply codes keep the names a log is searched by`() {
            #expect(FilaOperation.fetchLog.rawValue == 16 && FilaOperation.allCases.allSatisfy { !$0.name.isEmpty })
            #expect(Set(FilaOperation.allCases.map(\.name)).count == FilaOperation.allCases.count)
            #expect(FilaReplyCode.protectedPath.name == "guard" && FilaReplyCode.notFound.name == "missing")
        }

        @Test
        func `The path in a log line is a path, never a value`() {
            let request = xpc_dictionary_create(nil, nil, 0)
            xpc_dictionary_set_string(request, FilaWireKey.path, "/private/etc/hosts")
            Array("hunter2".utf8).withUnsafeBytes { xpc_dictionary_set_data(request, FilaWireKey.attributeValue, $0.baseAddress, $0.count) }
            xpc_dictionary_set_string(request, FilaWireKey.attributeName, "user.password")
            #expect(FilaLog.requestPath(request) == "/private/etc/hosts")

            let move = xpc_dictionary_create(nil, nil, 0)
            xpc_dictionary_set_string(move, FilaWireKey.path, "/a")
            xpc_dictionary_set_string(move, FilaWireKey.destination, "/b")
            #expect(FilaLog.requestPath(move) == "/a → /b")
            #expect(FilaLog.requestPath(xpc_dictionary_create(nil, nil, 0)) == "-")
        }
    }
#endif
