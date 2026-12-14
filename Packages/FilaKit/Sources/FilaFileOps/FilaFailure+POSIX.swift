import Darwin
import FilaProtocol
import Foundation

public extension FilaFailure {
    init(errno code: Int32 = Darwin.errno, path: String? = nil) {
        switch code {
        case ENOENT, ENOTDIR: self.init(code: .notFound, systemError: code, path: path)
        case EACCES, EPERM, EROFS: self.init(code: .notPermitted, systemError: code, path: path)
        case ECANCELED: self.init(code: .cancelled, systemError: code, path: path)
        default: self.init(code: .operationFailed, systemError: code, path: path)
        }
    }
}

@discardableResult
public func filaCheck(_ path: String?, _ body: () -> Int32) throws -> Int32 {
    let result = body()
    guard result >= 0 else { throw FilaFailure(errno: Darwin.errno, path: path) }
    return result
}
