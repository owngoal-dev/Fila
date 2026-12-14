import FilaProtocol

public extension FilaLog {
    static func describe(_ failure: FilaFailure) -> String {
        var line = failure.code.name
        if failure.systemError != 0 {
            line += " errno \(failure.systemError) \(failure.systemErrorDescription ?? "")"
        }
        if let reason = failure.reason {
            line += " \(reason.rawValue)"
        }
        return line
    }

    static func level(for code: FilaReplyCode) -> Level {
        switch code {
        case .success: .info
        case .notFound, .cancelled: .verbose
        case .protectedPath, .notPermitted, .invalidRequest, .wrongPassword: .warning
        case .operationFailed: .error
        }
    }
}
