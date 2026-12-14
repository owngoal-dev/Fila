import FilaProtocol
import Foundation

public struct ArchiveEntry: Sendable, Hashable {
    public var declaredPath: String
    public var kind: FileKind
    public var byteCount: Int64?
    public var mode: mode_t
    public var modified: Date?
    public var linkTarget: String?
    public var hardLinkTarget: String?
    public var isEncrypted = false

    public var isDirectory: Bool { kind == .directory }
    public var isSymbolicLink: Bool { kind == .symbolicLink }
    public var isFinderMetadata: Bool { ArchivePath.isFinderMetadata(declaredPath) }
    // Strip setuid/setgid/sticky on extraction so root-run helper never plants privileged binaries.
    public var permissions: mode_t { mode & 0o777 }
    public var name: String { (declaredPath as NSString).lastPathComponent }
    public var relativePath: String? { ArchivePath.validated(declaredPath) }

    public var isRootDirectory: Bool {
        isDirectory && !declaredPath.isEmpty && declaredPath.utf8.first != UInt8(ascii: "/")
            && ArchivePath.components(of: declaredPath).allSatisfy { $0.utf8.elementsEqual(".".utf8) }
    }
}
