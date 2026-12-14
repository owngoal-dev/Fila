import Foundation

public enum ArchiveFormat: String, Codable, Sendable, Hashable, CaseIterable {
    case zip, tarZstd, tar, tarGzip, tarBzip2, tarXz, tarLzma, tarLzip, tarLz4

    public var filenameExtension: String {
        switch self {
        case .zip: "zip"
        case .tarZstd: "tar.zst"
        case .tar: "tar"
        case .tarGzip: "tar.gz"
        case .tarBzip2: "tar.bz2"
        case .tarXz: "tar.xz"
        case .tarLzma: "tar.lzma"
        case .tarLzip: "tar.lz"
        case .tarLz4: "tar.lz4"
        }
    }
}

public enum ZipCompression: String, Codable, Sendable, Hashable, CaseIterable {
    case balanced, smallest, store
}

public struct ArchiveSelection: Codable, Sendable, Hashable {
    public var index: Int64
    public var declaredPath: String

    public init(index: Int64, declaredPath: String) {
        self.index = index
        self.declaredPath = declaredPath
    }
}

public enum ZipEncryption: String, Codable, Sendable, Hashable, CaseIterable {
    case aes256, zipCrypto
}

public struct ArchiveOptions: Codable, Sendable, Hashable {
    public var format: ArchiveFormat
    public var zipCompression: ZipCompression
    public var encryption: ZipEncryption
    public var password: String?
    public var members: [ArchiveSelection]?
    public var organizeExtraction: Bool?

    public init(
        format: ArchiveFormat = .zip,
        zipCompression: ZipCompression = .balanced,
        encryption: ZipEncryption = .aes256,
        password: String? = nil,
        members: [ArchiveSelection]? = nil,
        organizeExtraction: Bool? = nil,
    ) {
        self.format = format
        self.zipCompression = zipCompression
        self.encryption = encryption
        self.password = password
        self.members = members
        self.organizeExtraction = organizeExtraction
    }
}

public struct ArchiveHelperTask: Codable, Sendable {
    public var request: JobRequest
    public var bootstrapRoot: String

    public init(request: JobRequest, bootstrapRoot: String) {
        self.request = request
        self.bootstrapRoot = bootstrapRoot
    }
}

public enum ArchiveHelperLine: Codable, Sendable, Hashable {
    case progress(JobProgress)
    case note(String)
    case completed(FilaFailure, skipped: Int64)
}
