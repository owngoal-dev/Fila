import Foundation

public enum PublishPolicy: Sendable, Equatable {
    case failIfExists
    case replace
}

public enum WriteFailure: Error, Sendable, Equatable {
    case alreadyExists(ServicePath)
    case notFound(ServicePath)
    case notEmpty(ServicePath)
    case publicationUnknown(ServicePath)
}

public protocol WritableFileService: FileService {
    func createDirectory(_ directory: ServicePath) async throws
    func writeFile(from descriptor: Int32, size: Int64, to destination: ServicePath, policy: PublishPolicy, progress: @escaping @Sendable (TransferProgress) -> Void) async throws
    func removeFile(_ path: ServicePath) async throws
    func removeEmptyDirectory(_ path: ServicePath) async throws
    func move(_ source: ServicePath, to destination: ServicePath, policy: PublishPolicy) async throws
}

public protocol DescriptorFileService: FileService {
    func openForReading(_ path: ServicePath) async throws -> Int32
}
