import Foundation

public struct MachOImage: Sendable {
    public enum FileType: UInt32, Sendable, Hashable {
        case object = 1, executable = 2, fixedVMLibrary = 3, core = 4, preload = 5
        case dynamicLibrary = 6, dynamicLinker = 7, bundle = 8, dynamicLibraryStub = 9
        case debugSymbols = 10, kernelExtension = 11, fileSet = 12
    }

    struct SignatureLocation: Sendable, Hashable {
        var offset: Int64
        var byteCount: Int64
    }

    public struct Slice: Sendable, Hashable {
        public var cpuType: Int32
        public var cpuSubtype: Int32
        public var architecture: String
        public var fileType: FileType?
        public var isSixtyFourBit: Bool
        public var isBigEndian: Bool
        public var offset: Int64
        public var byteCount: Int64
        public var uuid: UUID?
        public var linkedLibraries: [String]
        public var installName: String?
        public var isEncrypted: Bool
        public var isCodeSigned: Bool
        var signature: SignatureLocation?
    }

    public let slices: [Slice]
    public let isUniversal: Bool
    let reader: DescriptorReader

    public init(descriptor: Int32) throws {
        let reader = try DescriptorReader(descriptor: descriptor)
        self.reader = reader
        let magic = try reader.readUpTo(at: 0, count: 4)
        guard magic.count == 4 else { throw FormatFailure.notRecognised }
        switch [UInt8](magic) {
        case [0xCA, 0xFE, 0xBA, 0xBE]: (slices, isUniversal) = try (Self.fatSlices(reader, bigEndian: true, is64: false), true)
        case [0xBE, 0xBA, 0xFE, 0xCA]: (slices, isUniversal) = try (Self.fatSlices(reader, bigEndian: false, is64: false), true)
        case [0xCA, 0xFE, 0xBA, 0xBF]: (slices, isUniversal) = try (Self.fatSlices(reader, bigEndian: true, is64: true), true)
        case [0xBF, 0xBA, 0xFE, 0xCA]: (slices, isUniversal) = try (Self.fatSlices(reader, bigEndian: false, is64: true), true)
        default: (slices, isUniversal) = try ([Self.slice(reader, at: 0, byteCount: reader.byteCount)], false)
        }
    }

    public func entitlements(of slice: Slice, maximumByteCount: Int64 = 128 * 1024) throws -> PropertyListDocument? {
        guard let signature = slice.signature, signature.byteCount >= 12 else { return nil }
        let index = try reader.readUpTo(at: signature.offset, count: min(Int(signature.byteCount), 12 + 64 * 8))
        guard try index.bigEndian(at: 0) as UInt32 == Self.embeddedSignatureMagic else { return nil }
        let count: UInt32 = try index.bigEndian(at: 8)
        guard count <= 64 else { throw FormatFailure.damaged("its code signature could not be read") }
        for position in 0 ..< Int(count) {
            let blobOffset: UInt32 = try index.bigEndian(at: 12 + position * 8 + 4)
            guard Int64(blobOffset) + 8 <= signature.byteCount else { continue }
            let header = try reader.read(at: signature.offset + Int64(blobOffset), count: 8)
            guard try header.bigEndian(at: 0) as UInt32 == Self.entitlementsMagic else { continue }
            let length: UInt32 = try header.bigEndian(at: 4)
            guard length > 8, Int64(blobOffset) + Int64(length) <= signature.byteCount else {
                throw FormatFailure.damaged("its entitlements are truncated")
            }
            guard Int64(length) - 8 <= maximumByteCount else {
                throw FormatFailure.tooLarge(byteCount: Int64(length) - 8, limit: maximumByteCount)
            }
            return try PropertyListDocument(data: reader.read(at: signature.offset + Int64(blobOffset) + 8, count: Int(length) - 8))
        }
        return nil
    }

    private static func fatSlices(_ reader: DescriptorReader, bigEndian: Bool, is64: Bool) throws -> [Slice] {
        let header = try reader.read(at: 0, count: 8)
        let count: UInt32 = try header.integer(at: 4, bigEndian: bigEndian)
        guard count > 0, count <= 8 else { throw FormatFailure.damaged("its list of architectures could not be read") }
        let entrySize = is64 ? 32 : 20
        let table = try reader.read(at: 8, count: Int(count) * entrySize)
        var remainingCommands = maximumLoadCommandByteCount
        return try (0 ..< Int(count)).map { index in
            let base = index * entrySize
            let offset: Int64, byteCount: Int64
            if is64 {
                guard let checkedOffset = try Int64(exactly: table.integer(at: base + 8, bigEndian: bigEndian) as UInt64),
                      let checkedCount = try Int64(exactly: table.integer(at: base + 16, bigEndian: bigEndian) as UInt64)
                else { throw FormatFailure.damaged("one of its architectures is invalid") }
                (offset, byteCount) = (checkedOffset, checkedCount)
            } else {
                offset = try Int64(table.integer(at: base + 8, bigEndian: bigEndian) as UInt32)
                byteCount = try Int64(table.integer(at: base + 12, bigEndian: bigEndian) as UInt32)
            }
            guard offset >= Int64(8 + Int(count) * entrySize) else {
                throw FormatFailure.damaged("its architecture list is invalid")
            }
            let header = try reader.read(at: offset, count: 24)
            let magic: UInt32 = try header.littleEndian(at: 0)
            let swapped = magic == 0xCEFA_EDFE || magic == 0xCFFA_EDFE
            let commands: UInt32 = try header.integer(at: 20, bigEndian: swapped)
            guard Int64(commands) <= remainingCommands else {
                throw FormatFailure.tooLarge(byteCount: maximumLoadCommandByteCount + 1, limit: maximumLoadCommandByteCount)
            }
            remainingCommands -= Int64(commands)
            return try slice(reader, at: offset, byteCount: byteCount)
        }
    }

    private static func slice(_ reader: DescriptorReader, at offset: Int64, byteCount: Int64) throws -> Slice {
        guard offset >= 0, offset <= reader.byteCount, byteCount > 0, byteCount <= reader.byteCount - offset else {
            throw FormatFailure.damaged("one of its architectures is missing from the file")
        }
        let header = try reader.read(at: offset, count: Int(min(byteCount, 32)))
        guard header.count >= 28 else { throw FormatFailure.notRecognised }
        let is64: Bool, bigEndian: Bool
        switch [UInt8](header.prefix(4)) {
        case [0xCF, 0xFA, 0xED, 0xFE]: (is64, bigEndian) = (true, false)
        case [0xCE, 0xFA, 0xED, 0xFE]: (is64, bigEndian) = (false, false)
        case [0xFE, 0xED, 0xFA, 0xCF]: (is64, bigEndian) = (true, true)
        case [0xFE, 0xED, 0xFA, 0xCE]: (is64, bigEndian) = (false, true)
        default: throw FormatFailure.notRecognised
        }
        let headerByteCount = is64 ? 32 : 28
        guard byteCount >= headerByteCount else { throw FormatFailure.damaged("its Mach-O header is truncated") }
        func headerWord(_ at: Int) throws -> UInt32 { try header.integer(at: at, bigEndian: bigEndian) }

        let cpuType = try Int32(bitPattern: headerWord(4))
        let cpuSubtype = try Int32(bitPattern: headerWord(8))
        var slice = try Slice(
            cpuType: cpuType, cpuSubtype: cpuSubtype,
            architecture: architectureName(cpuType: cpuType, cpuSubtype: cpuSubtype),
            fileType: FileType(rawValue: headerWord(12)),
            isSixtyFourBit: is64, isBigEndian: bigEndian,
            offset: offset, byteCount: byteCount,
            uuid: nil, linkedLibraries: [], installName: nil, isEncrypted: false, isCodeSigned: false,
        )

        let commandCount = try headerWord(16)
        let commandsByteCount = try headerWord(20)
        guard Int64(commandsByteCount) <= min(byteCount - Int64(headerByteCount), maximumLoadCommandByteCount) else {
            throw FormatFailure.damaged("its header describes more data than the file holds")
        }
        guard commandCount <= 16384, UInt64(commandCount) * 8 <= commandsByteCount else {
            throw FormatFailure.damaged("its header is too large to read")
        }

        let commands = try reader.read(at: offset + Int64(headerByteCount), count: Int(commandsByteCount))
        func word(_ at: Int) throws -> UInt32 { try commands.integer(at: at, bigEndian: bigEndian) }

        var cursor = 0
        for _ in 0 ..< commandCount {
            guard cursor + 8 <= commands.count else { throw FormatFailure.damaged("its load command list is truncated") }
            let command = try word(cursor)
            let size = try Int(word(cursor + 4))
            guard size >= 8, size % (is64 ? 8 : 4) == 0, size <= commands.count - cursor else {
                throw FormatFailure.damaged("part of its header is the wrong size")
            }
            switch command {
            case LoadCommand.uuid where size >= 24:
                let b = commands.subdata(in: cursor + 8 ..< cursor + 24)
                slice.uuid = UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
            case LoadCommand.loadDylib, LoadCommand.loadWeakDylib, LoadCommand.reexportDylib, LoadCommand.loadUpwardDylib:
                if let name = try dylibName(commands, at: cursor, size: size, word: word) {
                    slice.linkedLibraries.append(name)
                }
            case LoadCommand.identifyDylib:
                slice.installName = try dylibName(commands, at: cursor, size: size, word: word)
            case LoadCommand.encryptionInfo, LoadCommand.encryptionInfo64:
                guard size >= 20 else { break }
                slice.isEncrypted = try word(cursor + 16) != 0
            case LoadCommand.codeSignature where size >= 16:
                let dataOffset = try Int64(word(cursor + 8))
                let dataByteCount = try Int64(word(cursor + 12))
                slice.isCodeSigned = true
                if dataByteCount > 0, dataOffset + dataByteCount <= byteCount {
                    slice.signature = SignatureLocation(offset: offset + dataOffset, byteCount: dataByteCount)
                }
            default: break
            }
            cursor += size
        }
        guard cursor == commands.count else { throw FormatFailure.damaged("its load commands do not match the header") }
        return slice
    }

    private static func dylibName(_ commands: Data, at cursor: Int, size: Int, word: (Int) throws -> UInt32) throws -> String? {
        guard size >= 24 else { return nil }
        let nameOffset = try Int(word(cursor + 8))
        guard nameOffset >= 12, nameOffset < size else { return nil }
        return try commands.string(at: cursor + nameOffset, count: size - nameOffset)
    }

    private static let maximumLoadCommandByteCount: Int64 = 16 * 1024 * 1024
    private static let embeddedSignatureMagic: UInt32 = 0xFADE_0CC0
    private static let entitlementsMagic: UInt32 = 0xFADE_7171

    private enum LoadCommand {
        static let loadDylib: UInt32 = 0x0C
        static let identifyDylib: UInt32 = 0x0D
        static let uuid: UInt32 = 0x1B
        static let codeSignature: UInt32 = 0x1D
        static let encryptionInfo: UInt32 = 0x21
        static let encryptionInfo64: UInt32 = 0x2C
        static let loadWeakDylib: UInt32 = 0x8000_0018
        static let reexportDylib: UInt32 = 0x8000_001F
        static let loadUpwardDylib: UInt32 = 0x8000_0023
    }
}

func architectureName(cpuType: Int32, cpuSubtype: Int32) -> String {
    let subtype = cpuSubtype & 0x00FF_FFFF
    switch (cpuType, subtype) {
    case (0x0100_000C, 0): return "arm64"
    case (0x0100_000C, 1): return "arm64v8"
    case (0x0100_000C, 2): return "arm64e"
    case (0x0200_000C, 1): return "arm64_32"
    case (0x0000_000C, 6): return "armv6"
    case (0x0000_000C, 9): return "armv7"
    case (0x0000_000C, 11): return "armv7s"
    case (0x0000_000C, 12): return "armv7k"
    case (0x0100_0007, 3): return "x86_64"
    case (0x0100_0007, 8): return "x86_64h"
    case (0x0000_0007, _): return "i386"
    case (0x0000_000C, _): return "arm"
    case (0x0100_000C, _): return "arm64"
    default: return "cputype \(cpuType) subtype \(subtype)"
    }
}
