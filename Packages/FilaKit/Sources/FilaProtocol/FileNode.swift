import Foundation

public enum FileKind: UInt64, Sendable, Hashable {
    case unknown = 0
    case regular = 1
    case directory = 2
    case symbolicLink = 3
    case fifo = 4
    case socket = 5
    case blockDevice = 6
    case characterDevice = 7

    public init(modeBits: mode_t) {
        switch modeBits & S_IFMT {
        case S_IFREG: self = .regular
        case S_IFDIR: self = .directory
        case S_IFLNK: self = .symbolicLink
        case S_IFIFO: self = .fifo
        case S_IFSOCK: self = .socket
        case S_IFBLK: self = .blockDevice
        case S_IFCHR: self = .characterDevice
        default: self = .unknown
        }
    }
}

public struct SymbolicLink: Sendable, Hashable {
    public var target: String
    public var resolvedKind: FileKind?

    public init(target: String, resolvedKind: FileKind?) {
        self.target = target
        self.resolvedKind = resolvedKind
    }

    public var isBroken: Bool { resolvedKind == nil }
}

public struct FileNode: Sendable, Hashable {
    public var name: String
    public var kind: FileKind
    public var size: Int64
    public var allocatedSize: Int64
    public var modified: Double
    public var created: Double
    public var accessed: Double
    public var mode: mode_t
    public var ownerID: uid_t
    public var groupID: gid_t
    public var systemFlags: UInt32
    public var linkCount: UInt64
    public var inode: UInt64
    public var link: SymbolicLink?

    public init(
        name: String,
        kind: FileKind,
        size: Int64,
        allocatedSize: Int64,
        modified: Double,
        created: Double,
        accessed: Double,
        mode: mode_t,
        ownerID: uid_t,
        groupID: gid_t,
        systemFlags: UInt32,
        linkCount: UInt64,
        inode: UInt64,
        link: SymbolicLink? = nil,
    ) {
        self.name = name
        self.kind = kind
        self.size = size
        self.allocatedSize = allocatedSize
        self.modified = modified
        self.created = created
        self.accessed = accessed
        self.mode = mode
        self.ownerID = ownerID
        self.groupID = groupID
        self.systemFlags = systemFlags
        self.linkCount = linkCount
        self.inode = inode
        self.link = link
    }

    public var isHidden: Bool { name.hasPrefix(".") || systemFlags & UInt32(UF_HIDDEN) != 0 }
    public var isImmutable: Bool { systemFlags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) != 0 }
    public var isNavigable: Bool { kind == .directory || link?.resolvedKind == .directory }
    public var isShareable: Bool { kind == .regular || link?.resolvedKind == .regular }
}

public struct ExtendedAttribute: Sendable, Hashable {
    public var name: String
    public var byteCount: Int64

    public init(name: String, byteCount: Int64) {
        self.name = name
        self.byteCount = byteCount
    }
}

public struct FileDetails: Sendable, Hashable {
    public var path: String
    public var node: FileNode
    public var extendedAttributes: [ExtendedAttribute]
    public var hasAccessControlList: Bool
    public var isDestructionProtected: Bool

    public init(
        path: String,
        node: FileNode,
        extendedAttributes: [ExtendedAttribute],
        hasAccessControlList: Bool,
        isDestructionProtected: Bool,
    ) {
        self.path = path
        self.node = node
        self.extendedAttributes = extendedAttributes
        self.hasAccessControlList = hasAccessControlList
        self.isDestructionProtected = isDestructionProtected
    }
}

public struct VolumeInfo: Sendable, Hashable {
    public var mountPoint: String
    public var deviceName: String
    public var filesystemType: String
    public var totalByteCount: Int64
    public var availableByteCount: Int64
    public var isReadOnly: Bool
    public var deviceIdentifier: UInt64
    public var ownerUID: UInt32

    public init(
        mountPoint: String,
        deviceName: String,
        filesystemType: String,
        totalByteCount: Int64,
        availableByteCount: Int64,
        isReadOnly: Bool,
        deviceIdentifier: UInt64,
        ownerUID: UInt32,
    ) {
        self.mountPoint = mountPoint
        self.deviceName = deviceName
        self.filesystemType = filesystemType
        self.totalByteCount = totalByteCount
        self.availableByteCount = availableByteCount
        self.isReadOnly = isReadOnly
        self.deviceIdentifier = deviceIdentifier
        self.ownerUID = ownerUID
    }
}

public enum NodeTemplate: Sendable, Hashable {
    case directory
    case emptyFile
    case symbolicLink(target: String)
    case hardLink(existing: String)
}

public struct AttributeChange: Sendable, Hashable {
    public static var newItemDefaults: Self {
        if geteuid() == 0 {
            Self(mode: 0o777, ownerID: 501, groupID: 501)
        } else {
            Self(mode: 0o777)
        }
    }

    public var mode: mode_t?
    public var ownerID: uid_t?
    public var groupID: gid_t?
    public var modified: Double?
    public var accessed: Double?
    public var systemFlags: UInt32?
    public var extendedAttribute: (name: String, value: Data?)?
    public var isRecursive: Bool

    public init(
        mode: mode_t? = nil,
        ownerID: uid_t? = nil,
        groupID: gid_t? = nil,
        modified: Double? = nil,
        accessed: Double? = nil,
        systemFlags: UInt32? = nil,
        extendedAttribute: (name: String, value: Data?)? = nil,
        isRecursive: Bool = false,
    ) {
        self.mode = mode
        self.ownerID = ownerID
        self.groupID = groupID
        self.modified = modified
        self.accessed = accessed
        self.systemFlags = systemFlags
        self.extendedAttribute = extendedAttribute
        self.isRecursive = isRecursive
    }

    public static func == (lhs: AttributeChange, rhs: AttributeChange) -> Bool {
        lhs.mode == rhs.mode && lhs.ownerID == rhs.ownerID && lhs.groupID == rhs.groupID
            && lhs.modified == rhs.modified && lhs.accessed == rhs.accessed
            && lhs.systemFlags == rhs.systemFlags && lhs.isRecursive == rhs.isRecursive
            && lhs.extendedAttribute?.name == rhs.extendedAttribute?.name
            && lhs.extendedAttribute?.value == rhs.extendedAttribute?.value
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(mode)
        hasher.combine(ownerID)
        hasher.combine(groupID)
        hasher.combine(modified)
        hasher.combine(accessed)
        hasher.combine(systemFlags)
        hasher.combine(extendedAttribute?.name)
        hasher.combine(extendedAttribute?.value)
        hasher.combine(isRecursive)
    }
}

public struct AttributeOutcome: Sendable, Hashable {
    public var unchangedSharedFiles: Int

    public init(unchangedSharedFiles: Int = 0) {
        self.unchangedSharedFiles = unchangedSharedFiles
    }
}
