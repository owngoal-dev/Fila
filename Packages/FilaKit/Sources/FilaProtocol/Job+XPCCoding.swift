#if canImport(XPC)
    import Foundation
    import XPC

    public extension JobNotification {
        func encode(into request: xpc_object_t) {
            xpc_dictionary_set_string(request, FilaWireKey.notificationCompletedTitle, completedTitle)
            xpc_dictionary_set_string(request, FilaWireKey.notificationSkippedTitle, skippedTitle)
            xpc_dictionary_set_string(request, FilaWireKey.notificationFailedTitle, failedTitle)
            xpc_dictionary_set_string(request, FilaWireKey.notificationSubject, subject)
        }

        init?(decoding request: xpc_object_t) {
            guard let completed = xpc_dictionary_get_string(request, FilaWireKey.notificationCompletedTitle),
                  let skipped = xpc_dictionary_get_string(request, FilaWireKey.notificationSkippedTitle),
                  let failed = xpc_dictionary_get_string(request, FilaWireKey.notificationFailedTitle),
                  let subject = xpc_dictionary_get_string(request, FilaWireKey.notificationSubject)
            else { return nil }
            self.init(
                completedTitle: String(cString: completed),
                skippedTitle: String(cString: skipped),
                failedTitle: String(cString: failed),
                subject: String(cString: subject)
            )
        }
    }

    public extension JobRequest {
        func encode(into request: xpc_object_t) {
            xpc_dictionary_set_uint64(request, FilaWireKey.jobKind, kind.rawValue)
            let array = xpc_array_create(nil, 0)
            for source in sources {
                xpc_array_set_string(array, FilaXPC.arrayAppend, source)
            }
            xpc_dictionary_set_value(request, FilaWireKey.sources, array)
            if let destination { xpc_dictionary_set_string(request, FilaWireKey.destination, destination) }
            xpc_dictionary_set_bool(request, FilaWireKey.useTrash, useTrash)
            if let trashID { xpc_dictionary_set_string(request, FilaWireKey.trashID, trashID.uuidString) }
            if let taskID { xpc_dictionary_set_string(request, FilaWireKey.taskID, taskID.uuidString) }
            xpc_dictionary_set_bool(request, FilaWireKey.overwrite, overwrite)
            xpc_dictionary_set_bool(request, FilaWireKey.overrideGuard, overrideGuard)
            query?.encode(into: request)
            archive?.encode(into: request)
            notification?.encode(into: request)
        }

        init?(decoding request: xpc_object_t) {
            guard let kind = FilaJobKind(rawValue: xpc_dictionary_get_uint64(request, FilaWireKey.jobKind)),
                  let array = xpc_dictionary_get_array(request, FilaWireKey.sources) else { return nil }
            var sources: [String] = []
            for index in 0 ..< xpc_array_get_count(array) {
                guard let value = xpc_array_get_string(array, index) else { return nil }
                sources.append(String(cString: value))
            }
            guard !sources.isEmpty else { return nil }
            var trashID: UUID?
            if let text = xpc_dictionary_get_string(request, FilaWireKey.trashID) {
                guard let identity = UUID(uuidString: String(cString: text)) else { return nil }
                trashID = identity
            }
            var taskID: UUID?
            if let text = xpc_dictionary_get_string(request, FilaWireKey.taskID) {
                guard let identity = UUID(uuidString: String(cString: text)) else { return nil }
                taskID = identity
            }
            self.init(
                kind: kind,
                sources: sources,
                destination: xpc_dictionary_get_string(request, FilaWireKey.destination).map { String(cString: $0) },
                useTrash: xpc_dictionary_get_bool(request, FilaWireKey.useTrash),
                trashID: trashID,
                taskID: taskID,
                overwrite: xpc_dictionary_get_bool(request, FilaWireKey.overwrite),
                overrideGuard: xpc_dictionary_get_bool(request, FilaWireKey.overrideGuard),
                query: SearchQuery(decoding: request),
                archive: ArchiveOptions(decoding: request),
                notification: JobNotification(decoding: request)
            )
        }
    }

    public extension JobEvent {
        func encoded(jobIdentifier: UInt64) -> xpc_object_t {
            let message = xpc_dictionary_create(nil, nil, 0)
            xpc_dictionary_set_uint64(message, FilaWireKey.operation, FilaOperation.jobEvent.rawValue)
            xpc_dictionary_set_uint64(message, FilaWireKey.jobIdentifier, jobIdentifier)
            switch self {
            case let .progress(progress):
                xpc_dictionary_set_bool(message, FilaWireKey.jobPhase, false)
                xpc_dictionary_set_int64(message, FilaWireKey.bytesDone, progress.bytesDone)
                xpc_dictionary_set_int64(message, FilaWireKey.bytesTotal, progress.bytesTotal)
                xpc_dictionary_set_int64(message, FilaWireKey.itemsDone, progress.itemsDone)
                xpc_dictionary_set_int64(message, FilaWireKey.itemsTotal, progress.itemsTotal)
                xpc_dictionary_set_string(message, FilaWireKey.path, progress.currentPath)
            case let .completed(failure, skipped):
                xpc_dictionary_set_bool(message, FilaWireKey.jobPhase, true)
                failure.encode(into: message)
                xpc_dictionary_set_int64(message, FilaWireKey.skippedItems, skipped)
            }
            return message
        }

        static func decode(_ message: xpc_object_t) -> (jobIdentifier: UInt64, event: JobEvent)? {
            guard xpc_get_type(message) == FilaXPC.typeDictionary,
                  xpc_dictionary_get_uint64(message, FilaWireKey.operation) == FilaOperation.jobEvent.rawValue
            else { return nil }
            let identifier = xpc_dictionary_get_uint64(message, FilaWireKey.jobIdentifier)
            let path = xpc_dictionary_get_string(message, FilaWireKey.path).map { String(cString: $0) }
            if xpc_dictionary_get_bool(message, FilaWireKey.jobPhase) {
                let code = FilaReplyCode(rawValue: xpc_dictionary_get_int64(message, FilaWireKey.code)) ?? .operationFailed
                return (identifier, .completed(
                    FilaFailure(
                        code: code,
                        systemError: Int32(truncatingIfNeeded: xpc_dictionary_get_int64(message, FilaWireKey.errno)),
                        path: path,
                        reason: xpc_dictionary_get_string(message, FilaWireKey.failureReason)
                            .flatMap { FilaFailureReason(rawValue: String(cString: $0)) },
                    ),
                    skipped: max(0, xpc_dictionary_get_int64(message, FilaWireKey.skippedItems)),
                ))
            }
            return (identifier, .progress(JobProgress(
                bytesDone: xpc_dictionary_get_int64(message, FilaWireKey.bytesDone),
                bytesTotal: xpc_dictionary_get_int64(message, FilaWireKey.bytesTotal),
                itemsDone: xpc_dictionary_get_int64(message, FilaWireKey.itemsDone),
                itemsTotal: xpc_dictionary_get_int64(message, FilaWireKey.itemsTotal),
                currentPath: path ?? "",
            )))
        }
    }

    public extension JobSnapshot {
        func encoded() -> xpc_object_t {
            let dictionary = xpc_dictionary_create(nil, nil, 0)
            xpc_dictionary_set_uint64(dictionary, FilaWireKey.jobIdentifier, identifier)
            xpc_dictionary_set_string(dictionary, FilaWireKey.taskID, taskID.uuidString)
            xpc_dictionary_set_uint64(dictionary, FilaWireKey.jobKind, kind.rawValue)
            let array = xpc_array_create(nil, 0)
            for source in sources {
                xpc_array_set_string(array, FilaXPC.arrayAppend, source)
            }
            xpc_dictionary_set_value(dictionary, FilaWireKey.sources, array)
            if let destination { xpc_dictionary_set_string(dictionary, FilaWireKey.destination, destination) }
            switch status {
            case let .running(progress):
                xpc_dictionary_set_bool(dictionary, FilaWireKey.jobPhase, false)
                if let progress {
                    xpc_dictionary_set_int64(dictionary, FilaWireKey.bytesDone, progress.bytesDone)
                    xpc_dictionary_set_int64(dictionary, FilaWireKey.bytesTotal, progress.bytesTotal)
                    xpc_dictionary_set_int64(dictionary, FilaWireKey.itemsDone, progress.itemsDone)
                    xpc_dictionary_set_int64(dictionary, FilaWireKey.itemsTotal, progress.itemsTotal)
                    xpc_dictionary_set_string(dictionary, FilaWireKey.path, progress.currentPath)
                }
            case let .completed(failure, skipped):
                xpc_dictionary_set_bool(dictionary, FilaWireKey.jobPhase, true)
                failure.encode(into: dictionary)
                xpc_dictionary_set_int64(dictionary, FilaWireKey.skippedItems, skipped)
            }
            return dictionary
        }

        init?(decoding dictionary: xpc_object_t) {
            guard xpc_get_type(dictionary) == FilaXPC.typeDictionary,
                  let kind = FilaJobKind(rawValue: xpc_dictionary_get_uint64(dictionary, FilaWireKey.jobKind)),
                  let taskText = xpc_dictionary_get_string(dictionary, FilaWireKey.taskID),
                  let taskID = UUID(uuidString: String(cString: taskText)),
                  let array = xpc_dictionary_get_array(dictionary, FilaWireKey.sources) else { return nil }
            var sources: [String] = []
            for index in 0 ..< xpc_array_get_count(array) {
                guard let value = xpc_array_get_string(array, index) else { return nil }
                sources.append(String(cString: value))
            }
            guard !sources.isEmpty else { return nil }
            let identifier = xpc_dictionary_get_uint64(dictionary, FilaWireKey.jobIdentifier)
            let destination = xpc_dictionary_get_string(dictionary, FilaWireKey.destination).map { String(cString: $0) }
            let status: JobStatus
            if xpc_dictionary_get_bool(dictionary, FilaWireKey.jobPhase) {
                let code = FilaReplyCode(rawValue: xpc_dictionary_get_int64(dictionary, FilaWireKey.code)) ?? .operationFailed
                let failure = FilaFailure(
                    code: code,
                    systemError: Int32(truncatingIfNeeded: xpc_dictionary_get_int64(dictionary, FilaWireKey.errno)),
                    path: xpc_dictionary_get_string(dictionary, FilaWireKey.path).map { String(cString: $0) },
                    reason: xpc_dictionary_get_string(dictionary, FilaWireKey.failureReason)
                        .flatMap { FilaFailureReason(rawValue: String(cString: $0)) },
                )
                status = .completed(failure, skipped: max(0, xpc_dictionary_get_int64(dictionary, FilaWireKey.skippedItems)))
            } else if xpc_dictionary_get_value(dictionary, FilaWireKey.bytesDone) != nil {
                status = .running(JobProgress(
                    bytesDone: xpc_dictionary_get_int64(dictionary, FilaWireKey.bytesDone),
                    bytesTotal: xpc_dictionary_get_int64(dictionary, FilaWireKey.bytesTotal),
                    itemsDone: xpc_dictionary_get_int64(dictionary, FilaWireKey.itemsDone),
                    itemsTotal: xpc_dictionary_get_int64(dictionary, FilaWireKey.itemsTotal),
                    currentPath: xpc_dictionary_get_string(dictionary, FilaWireKey.path).map { String(cString: $0) } ?? "",
                ))
            } else {
                status = .running(nil)
            }
            self.init(
                identifier: identifier,
                taskID: taskID,
                kind: kind,
                sources: sources,
                destination: destination,
                status: status,
            )
        }
    }
#endif
