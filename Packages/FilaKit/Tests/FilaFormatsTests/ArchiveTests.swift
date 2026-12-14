@testable import FilaFormats
import FilaProtocol
import Foundation
import Testing

@Suite("Archive names")
struct ArchivePathTests {
    @Test
    func `A name that could land a write outside the destination is refused, not repaired`() {
        for bad in ["../escape", "../../../../etc/passwd", "/System/Library/x", "a/b/../../../c", "a/../b", "..", "", "/"] {
            #expect(ArchivePath.validated(bad) == nil)
        }
    }

    // "/" + combining mark/ZWJ/VS is one Character; kernel splits on the byte.
    @Test(arguments: ["../\u{301}x", "a/../\u{301}../x", "\u{301}/../../x", "../\u{200D}x", "../\u{FE0F}x", "/\u{301}x", "a/\u{0}/../../x"])
    func `A name is split where the kernel splits it`(declared: String) {
        #expect(ArchivePath.validated(declared) == nil)
    }

    @Test
    func `A combining mark after a slash starts the next component`() {
        #expect(ArchivePath.validated("a/\u{301}b") == "a/\u{301}b")
        #expect(ArchivePath.components(of: "a/\u{301}b") == ["a", "\u{301}b"])
        #expect(!ArchivePath.isComponent("../\u{301}x"))
        #expect(!ArchivePath.isComponent(".."))
        #expect(ArchivePath.isComponent("\u{301}x"))
    }

    @Test
    func `A link and a name nested under it are both legal names, so the check cannot end here`() {
        #expect(ArchivePath.validated("pwn") == "pwn")
        #expect(ArchivePath.validated("pwn/loot") == "pwn/loot")
    }

    @Test
    func `An ordinary name survives, tidied`() {
        #expect(ArchivePath.validated("./a/./b") == "a/b")
        #expect(ArchivePath.validated("nested//deeper/") == "nested/deeper")
        #expect(ArchivePath.validated("top.txt") == "top.txt")
        #expect(ArchivePath.validated("..hidden") == "..hidden")
    }
}

@Suite("Zip")
struct ZipTests {
    @Test
    func `A zip written here reads back with its tree, its modes and its symlink`() throws {
        try withScratch { scratch in
            let payload = samplePayload(byteCount: 300_000)
            let source = scratch.appendingPathComponent("payload.bin")
            try payload.write(to: source)
            let archive = scratch.appendingPathComponent("out.zip")
            let stamp = Date(timeIntervalSince1970: 1_700_000_000)
            try writeArchive(archive) { writer in
                try writer.addDirectory("nested/deeper", modified: stamp)
                try withDescriptor(reading: source) { try writer.addFile("nested/deeper/payload.bin", from: $0, mode: S_IFREG | 0o755, modified: stamp) }
                try writer.addSymbolicLink("nested/link", target: "deeper/payload.bin", modified: stamp)
                try writer.addData("top.txt", Data("hello".utf8), modified: stamp)
            }
            let archiveByteCount = try FileManager.default.attributesOfItem(atPath: archive.path)[.size] as? Int ?? 0
            #expect(archiveByteCount < payload.count)

            let entries = try listArchive(archive)
            #expect(entries.map(\.declaredPath) == ["nested/deeper/", "nested/deeper/payload.bin", "nested/link", "top.txt"])
            #expect(entries[0].kind == .directory && entries[0].modified == stamp && entries[0].relativePath == "nested/deeper")
            #expect(entries[1].kind == .regular && entries[1].mode & 0o777 == 0o755 && entries[1].byteCount == 300_000)
            #expect(entries[2].kind == .symbolicLink && entries[2].linkTarget == "deeper/payload.bin")

            try readArchive(archive) { (reader) throws in
                #expect(try reader.next()?.declaredPath == "nested/deeper/")
                #expect(try reader.next()?.declaredPath == "nested/deeper/payload.bin")
                #expect(try reader.data(maximumByteCount: 1 << 20) == payload)
                #expect(try reader.next()?.declaredPath == "nested/link")
                #expect(try reader.next()?.declaredPath == "top.txt")
                #expect(try String(decoding: reader.data(), as: UTF8.self) == "hello")
                #expect(try reader.next() == nil)
            }
        }
    }

    @Test
    func `An entry named ../../etc/passwd is listed and refused, because that is how an extractor writes into /System`() throws {
        try withScratch { scratch in
            let archive = scratch.appendingPathComponent("hostile.zip")
            try writeArchive(archive) { writer in
                try writer.addData("xx/xx/etc/passwd", Data("owned".utf8))
                try writer.addData("Xabsolute", Data("owned".utf8))
            }
            var bytes = try Data(contentsOf: archive)
            bytes.replaceEvery("xx/xx/etc/passwd", with: "../../etc/passwd")
            bytes.replaceEvery("Xabsolute", with: "/absolute")
            try bytes.write(to: archive)

            let entries = try listArchive(archive)
            #expect(entries.count == 2)
            #expect(entries[0].declaredPath == "../../etc/passwd")
            #expect(entries.allSatisfy { $0.relativePath == nil })
        }
    }

    @Test
    func `A name that is not UTF-8 lists with the bad bytes replaced and still extracts`() throws {
        try withScratch { scratch in
            let archive = scratch.appendingPathComponent("mojibake.zip")
            try writeArchive(archive) { try $0.addData("aXb.txt", Data("hello".utf8)) }
            var bytes = try Data(contentsOf: archive)
            bytes.replaceEvery("aXb.txt", with: Data([0x61, 0xFF, 0x62, 0x2E, 0x74, 0x78, 0x74]))
            try bytes.write(to: archive)

            let entry = try #require(listArchive(archive).first)
            #expect(entry.declaredPath.contains("\u{FFFD}"))
            #expect(entry.relativePath != nil)
        }
    }

    // Repeated so allocator reuse catches double-free in throwing init + deinit.
    @Test
    func `An initialiser that fails frees its handle exactly once`() {
        for _ in 0 ..< 500 {
            #expect(throws: (any Error).self) { try ArchiveWriter(descriptor: -1, format: .zip) }
            #expect(throws: (any Error).self) { try ArchiveReader(descriptor: -1) }
        }
    }

    @Test
    func `An empty archive is still a zip`() throws {
        try withScratch { scratch in
            let archive = scratch.appendingPathComponent("empty.zip")
            try writeArchive(archive) { _ in }
            #expect(try listArchive(archive).isEmpty)
        }
    }

    @Test
    func `A progress handler that says stop stops, on both sides`() throws {
        try withScratch { scratch in
            let source = scratch.appendingPathComponent("payload.bin")
            try samplePayload(byteCount: 400_000).write(to: source)
            let archive = scratch.appendingPathComponent("cancelled.zip")
            try withDescriptor(writing: archive) { descriptor in
                let writer = try ArchiveWriter(descriptor: descriptor, format: .zip)
                try withDescriptor(reading: source) { input in
                    #expect(throws: FormatFailure.cancelled) {
                        try writer.addFile("payload.bin", from: input) { done, _ in done < 100_000 }
                    }
                }
            }

            let whole = scratch.appendingPathComponent("whole.zip")
            try writeArchive(whole) { writer in
                try withDescriptor(reading: source) { try writer.addFile("payload.bin", from: $0) }
            }
            try readArchive(whole) { reader in
                _ = try reader.next()
                #expect(throws: FormatFailure.cancelled) {
                    try reader.read(progress: { done, _ in done < 100_000 }) { _, _ in }
                }
            }
        }
    }

    @Test
    func `Corruption fails loudly rather than extracting the wrong bytes`() throws {
        try withScratch { scratch in
            let archive = scratch.appendingPathComponent("corrupt.zip")
            try writeArchive(archive) { try $0.addData("payload.bin", samplePayload(byteCount: 4096)) }
            var bytes = try Data(contentsOf: archive)
            bytes[200] ^= 0xFF
            try bytes.write(to: archive)

            try readArchive(archive) { reader in
                _ = try reader.next()
                #expect(throws: FormatFailure.self) { try reader.data() }
            }
        }
    }

    // Stored member (`zip -0`) so flipping a byte hits CRC-32 without breaking deflate.
    private static let storedZip = """
    UEsDBAoAAAAAAAsbJV0/7PdJFAAAABQAAAAKAAAAbWVtYmVyLnR4dHRoZSBxdWljayBicm93biBm
    b3gKUEsBAh4DCgAAAAAACxslXT/s90kUAAAAFAAAAAoAAAAAAAAAAAAAAKSBAAAAAG1lbWJlci50
    eHRQSwUGAAAAAAEAAQA4AAAAPAAAAAAA
    """

    @Test
    func `A member whose checksum does not match fails instead of extracting the wrong bytes`() throws {
        try withScratch { scratch in
            let good = try #require(Data(base64Encoded: Self.storedZip, options: .ignoreUnknownCharacters))
            let archive = scratch.appendingPathComponent("stored.zip")
            try good.write(to: archive)
            try readArchive(archive) { reader in
                _ = try reader.next()
                #expect(try String(decoding: reader.data(), as: UTF8.self) == "the quick brown fox\n")
            }

            var corrupt = good
            corrupt.replaceEvery("quick", with: "quack")
            try corrupt.write(to: archive)
            try readArchive(archive) { reader in
                _ = try reader.next()
                #expect(throws: FormatFailure.self) { try reader.data() }
            }
        }
    }

    @Test
    func `Something that is not an archive is not recognised`() throws {
        try withScratch { scratch in
            for (name, bytes) in [("random.bin", samplePayload(byteCount: 4096)), ("boot.plist", Data("<?xml version=\"1.0\"?><plist/>".utf8))] {
                let url = scratch.appendingPathComponent(name)
                try bytes.write(to: url)
                #expect(throws: FormatFailure.notRecognised) { try listArchive(url) }
            }
        }
    }
}

@Suite("Tar")
struct TarTests {
    @Test
    func `An explicit archive root is hidden without changing child member positions`() throws {
        try withScratch { scratch in
            let archive = scratch.appendingPathComponent("control.tar.gz")
            // USTAR fixture with ./, ./control, .config/.
            let fixture = "H4sIAAAAAAAC/+3VPQrDMAyGYc09hU+QOMY/0FP0CiYkIbQ04DrQ49dkDC20g7vkfRZp0/AhqWmlOl0E57Za7Oub3nfaiHLyB+sjx1RGyjE1bb/cc1pulfP31n7O33S7/IMNXpQm/+ousb/GaTircX7mNQ0nwaH2v6z/OE9Vv8Dv9z+YoLn/AAAAAAAAAAAAAAAA33gBvOynjgAoAAA="
            try #require(Data(base64Encoded: fixture)).write(to: archive)
            let entries = try listArchive(archive)
            #expect(entries[0].isRootDirectory)
            let visible = entries.enumerated().filter { !$0.element.isRootDirectory }
            #expect(visible.map(\.offset) == [1, 2])
            #expect(visible.map(\.element.relativePath) == ["control", ".config"])
            #expect(ArchivePath.extractionFolderName(for: archive.lastPathComponent) == "control")
            #expect(ArchivePath.extractionFolderName(for: "control.tar.zst") == "control")
            #expect(ArchivePath.extractionFolderName(for: "Release.1.TAR.XZ") == "Release.1")
            #expect(ArchivePath.extractionFolderName(for: "notes.txt.gz") == "notes.txt")
        }
    }

    @Test
    func `A tar written here reads back with its tree, its modes and its symlink`() throws {
        try withScratch { scratch in
            let payload = samplePayload(byteCount: 200_000)
            let source = scratch.appendingPathComponent("payload.bin")
            try payload.write(to: source)
            let archive = scratch.appendingPathComponent("out.tar")
            let stamp = Date(timeIntervalSince1970: 1_700_000_000)
            let longPath = "nested/" + String(repeating: "deep/", count: 30) + "payload.bin"

            try writeArchive(archive, format: .tar) { writer in
                try writer.addDirectory("nested", modified: stamp)
                try withDescriptor(reading: source) { try writer.addFile("nested/payload.bin", from: $0, mode: 0o755, modified: stamp) }
                try writer.addSymbolicLink("nested/link", target: "payload.bin", modified: stamp)
                try writer.addData(longPath, Data("deep".utf8), modified: stamp)
            }

            let entries = try listArchive(archive)
            #expect(entries.map(\.declaredPath) == ["nested/", "nested/payload.bin", "nested/link", longPath])
            #expect(entries[0].kind == .directory && entries[0].modified == stamp)
            #expect(entries[1].mode & 0o777 == 0o755 && entries[1].byteCount == 200_000)
            #expect(entries[2].kind == .symbolicLink && entries[2].linkTarget == "payload.bin")

            try readArchive(archive) { reader in
                while let entry = try reader.next() {
                    if entry.declaredPath == "nested/payload.bin" {
                        #expect(try reader.data(maximumByteCount: 1 << 20) == payload)
                    }
                }
            }
        }
    }

    @Test
    func `A setuid bit survives into the listing and not out of it`() throws {
        try withScratch { scratch in
            let archive = scratch.appendingPathComponent("hostile.tar")
            try writeArchive(archive, format: .tar) { try $0.addData("payload", Data("owned".utf8), mode: 0o4755) }
            let entry = try #require(listArchive(archive).first)
            #expect(entry.mode & 0o7777 == 0o4755)
            #expect(entry.permissions == 0o755)
        }
    }

    @Test(arguments: [Date(timeIntervalSince1970: 1e300), Date(timeIntervalSince1970: -1e300), Date.distantFuture, Date.distantPast])
    func `An impossible modification time is clamped rather than trapped`(stamp: Date) throws {
        try withScratch { scratch in
            let archive = scratch.appendingPathComponent("stamped.tar")
            try writeArchive(archive, format: .tar) { try $0.addData("payload", Data("x".utf8), modified: stamp) }
            #expect(try listArchive(archive).count == 1)
        }
    }

    @Test
    func `A member streams into a descriptor without ever being held in memory`() throws {
        try withScratch { scratch in
            let payload = samplePayload(byteCount: 500_000)
            let source = scratch.appendingPathComponent("payload.bin")
            try payload.write(to: source)
            let archive = scratch.appendingPathComponent("out.tar")
            try writeArchive(archive, format: .tar) { writer in
                try withDescriptor(reading: source) { try writer.addFile("payload.bin", from: $0) }
            }

            let extracted = scratch.appendingPathComponent("extracted.bin")
            try readArchive(archive) { reader in
                _ = try reader.next()
                let written = try withDescriptor(writing: extracted) { try reader.read(into: $0) }
                #expect(written == 500_000)
            }
            #expect(try Data(contentsOf: extracted) == payload)
        }
    }

    @Test
    func `A tar.gz is read straight through, with no scratch file in between`() throws {
        try withScratch { scratch in
            let archive = scratch.appendingPathComponent("data.tar.gz")
            try writeArchive(archive, format: .tarGzip) { writer in
                try writer.addDirectory("usr/libexec")
                try writer.addData("usr/libexec/filad", samplePayload(byteCount: 90000))
            }
            let byteCount = try FileManager.default.attributesOfItem(atPath: archive.path)[.size] as? Int ?? 0
            #expect(byteCount < 90000)
            try readArchive(archive) { (reader) throws in
                #expect(try reader.next()?.declaredPath == "usr/libexec/")
                #expect(try reader.next()?.declaredPath == "usr/libexec/filad")
                #expect(try reader.data(maximumByteCount: 1 << 20) == samplePayload(byteCount: 90000))
            }
        }
    }

    @Test
    func `A tar.xz round trips, which is what iOS repositories ship`() throws {
        try withScratch { scratch in
            let archive = scratch.appendingPathComponent("data.tar.xz")
            try writeArchive(archive, format: .tarXz) { try $0.addData("control", Data("Package: wiki.qaq.fila\n".utf8)) }
            try readArchive(archive) { (reader) throws in
                #expect(try reader.next()?.declaredPath == "control")
                #expect(try String(decoding: reader.data(), as: UTF8.self) == "Package: wiki.qaq.fila\n")
            }
        }
    }

    private static let hardLinkTarGzip = """
    H4sIAAgFm2oAA+2UQQrDIBBFXfcUc4Iyo6M5jzTShAZD1NIevyZQaDahhZou6tt8xFl8/fwZQ3/u
    vR2O6Z5EIRDRMMOsjdGLZp6aoQZISzYGJRMCklJMArCUoVeuMdmQrUx22py7dc4NG/frR8FXPRYk
    dja4Fk6jT86nw6/tVHYmuhx9W7L9b/Q/H9b914pZAI07LKc/7//Q+0vZ9JevabT+KH9UUoCs+Vcq
    lUoxHqlLW1gADAAA
    """

    @Test
    func `A hard link is reported as one, so an extractor can refuse it`() throws {
        try withScratch { scratch in
            let archive = scratch.appendingPathComponent("hardlink.tar.gz")
            try #require(Data(base64Encoded: Self.hardLinkTarGzip, options: .ignoreUnknownCharacters)).write(to: archive)

            let entries = try listArchive(archive)
            #expect(entries.map(\.declaredPath) == ["original.txt", "second.txt", "link.txt"])
            #expect(entries[0].hardLinkTarget == nil)
            #expect(entries[1].hardLinkTarget == "original.txt")
            #expect(entries[2].kind == .symbolicLink && entries[2].linkTarget == "original.txt")
        }
    }
}

@Suite("Formats libarchive brought with it")
struct ForeignFormatTests {
    private static let sevenZip = """
    N3q8ryccAAQSQjTrpAAAAAAAAAAhAAAAAAAAAB6jl4oBACRQYWNrYWdlOiB3aWtpLnFhcS5maWxh
    CmhlbGxvIGZyb20gN3oKAAAAgTMHrg/QluR8nz9HQQQPcQz8Nkp4V/AIiTp2/4P5IH+c5wpcRys0
    JEPgvtrKM7MCzetIzaHBMp3RPA1zSGxQMXjiu6tXyProJgZSOOck7cvjU+boY9Mq0TssDWwQgYSN
    OQYgdaFrwpYURJLe5HSgeHdN3/oTt6AAABcGKQEJewAHCwEAASMDAQEFXQAQAAAMgKIKASb8Q84A
    AA==
    """

    @Test
    func `A 7z reads, which nothing hand-written here was ever going to do`() throws {
        try withScratch { scratch in
            let archive = scratch.appendingPathComponent("fixture.7z")
            try #require(Data(base64Encoded: Self.sevenZip, options: .ignoreUnknownCharacters)).write(to: archive)
            try readArchive(archive) { reader in
                var contents: [String: String] = [:]
                var members: [String: ArchiveEntry] = [:]
                while let entry = try reader.next() {
                    let name = try #require(entry.relativePath)
                    members[name] = entry
                    if entry.kind == .regular {
                        contents[name] = try String(decoding: reader.data(), as: UTF8.self)
                    }
                }
                #expect(contents["control"] == "Package: wiki.qaq.fila\n")
                #expect(contents["nested/inner.txt"] == "hello from 7z\n")
                let directory = try #require(members["nested"])
                #expect(directory.kind == .directory && directory.mode & S_IFMT == S_IFDIR)
                #expect(try #require(members["control"]).mode & S_IFMT == S_IFREG)
                #expect(members.values.allSatisfy { $0.mode & 0o777 != 0 })
            }
        }
    }

    private static let lonelyGzip = "H4sIAAAAAAACAwtITM5OTE+1UijPzM7UK0ws1EvLzEnkCkstKs7Mz7NSMNQz4AIAgpAVfiQAAAA="

    @Test
    func `A gzip that wraps a plain file lists as its one member`() throws {
        try withScratch { scratch in
            let archive = scratch.appendingPathComponent("payload.txt.gz")
            try #require(Data(base64Encoded: Self.lonelyGzip, options: .ignoreUnknownCharacters)).write(to: archive)
            try readArchive(archive, name: "payload.txt.gz") { reader in
                let entry = try #require(try reader.next())
                #expect(entry.declaredPath == "payload.txt")
                #expect(entry.byteCount == nil)
                #expect(try String(decoding: reader.data(), as: UTF8.self) == "Package: wiki.qaq.fila\nVersion: 1.0\n")
            }
        }
    }

    @Test
    func `An oversized member is refused before it is allocated, size in the header or not`() throws {
        try withScratch { scratch in
            let archive = scratch.appendingPathComponent("payload.txt.gz")
            try #require(Data(base64Encoded: Self.lonelyGzip, options: .ignoreUnknownCharacters)).write(to: archive)
            try readArchive(archive, name: "payload.txt.gz") { reader in
                _ = try reader.next()
                #expect(throws: FormatFailure.self) { try reader.data(maximumByteCount: 8) }
            }
        }
    }
}

@Suite("ar")
struct ArTests {
    private func debian(_ members: [(String, Data)]) -> Data {
        func field(_ text: String, _ width: Int) -> Data { Data(text.padding(toLength: width, withPad: " ", startingAt: 0).utf8) }
        var archive = Data("!<arch>\n".utf8)
        for (name, payload) in members {
            archive += field(name, 16) + field("1700000000", 12) + field("0", 6) + field("0", 6)
                + field("100644", 8) + field("\(payload.count)", 10) + Data("`\n".utf8) + payload
            if payload.count % 2 == 1 { archive += Data([0x0A]) }
        }
        return archive
    }

    @Test
    func `A .deb lists its members, and the control tarball opens through a second reader`() throws {
        try withScratch { scratch in
            let control = scratch.appendingPathComponent("control.tar.gz")
            try writeArchive(control, format: .tarGzip) { try $0.addData("control", Data("Package: wiki.qaq.fila\nVersion: 1.0\n".utf8)) }
            let package = scratch.appendingPathComponent("fila.deb")
            try debian([
                ("debian-binary", Data("2.0\n".utf8)),
                ("control.tar.gz", Data(contentsOf: control)),
                ("data.tar", Data(repeating: 0, count: 1024)),
            ]).write(to: package)

            let entries = try listArchive(package)
            #expect(entries.map(\.declaredPath) == ["debian-binary", "control.tar.gz", "data.tar"])
            #expect(entries.allSatisfy { $0.kind == .regular } && entries[0].mode & 0o777 == 0o644)

            let extracted = scratch.appendingPathComponent("extracted.tar.gz")
            try readArchive(package) { reader in
                while let entry = try reader.next() {
                    if entry.declaredPath == "control.tar.gz" {
                        try withDescriptor(writing: extracted) { try reader.read(into: $0) }
                    }
                }
            }
            try readArchive(extracted) { (reader) throws in
                #expect(try reader.next()?.declaredPath == "control")
                #expect(try String(decoding: reader.data(), as: UTF8.self) == "Package: wiki.qaq.fila\nVersion: 1.0\n")
            }
        }
    }
}

// `fila-archive` runs with empty env (C locale); verify `withArchiveLocale` preserves UTF-8 names.
@Suite("Names under the C locale")
struct ArchiveLocaleTests {
    private static let name = "What’s New 中文.html"

    @Test
    func `A zip entry flagged UTF-8 lists by its name`() throws {
        try withScratch { scratch in
            let archive = scratch.appendingPathComponent("flagged.zip")
            try Self.flaggedZip(named: Self.name).write(to: archive)
            try inCLocale {
                let entries = try listArchive(archive)
                #expect(entries.map(\.declaredPath) == [Self.name])
                #expect(entries.first?.relativePath == Self.name)
            }
        }
    }

    @Test(arguments: [ArchiveFormat.zip, .tar])
    func `A UTF-8 name and link target are written and read back`(format: ArchiveFormat) throws {
        try withScratch { scratch in
            let archive = scratch.appendingPathComponent("names." + format.filenameExtension)
            let folder = "文件夹"
            try inCLocale {
                try writeArchive(archive, format: format) { writer in
                    try writer.addDirectory(folder)
                    try writer.addData(folder + "/" + Self.name, Data("hello".utf8))
                    try writer.addSymbolicLink("链接", target: folder + "/" + Self.name)
                }
            }
            if format == .zip {
                #expect(try Data(contentsOf: archive)[7] & 0x08 != 0)
            }
            try inCLocale {
                try readArchive(archive) { reader in
                    #expect(try reader.next()?.relativePath == folder)
                    #expect(try reader.next()?.relativePath == folder + "/" + Self.name)
                    #expect(try String(decoding: reader.data(), as: UTF8.self) == "hello")
                    let link = try #require(try reader.next())
                    #expect(link.relativePath == "链接" && link.linkTarget == folder + "/" + Self.name)
                    #expect(try reader.next() == nil)
                }
            }
        }
    }

    @Test
    func `The caller's locale is back after a call that throws`() throws {
        try withScratch { scratch in
            let text = scratch.appendingPathComponent("plain.txt")
            try Data("not an archive".utf8).write(to: text)
            try inCLocale { c in
                try readArchive(text) { reader in
                    #expect(uselocale(nil) == c)
                    #expect(throws: FormatFailure.self) { try reader.next() }
                }
                #expect(uselocale(nil) == c)
            }
        }
    }

    private func inCLocale<T>(_ body: () throws -> T) throws -> T {
        try inCLocale { _ in try body() }
    }

    private func inCLocale<T>(_ body: (locale_t) throws -> T) throws -> T {
        let c = try #require(newlocale(LC_CTYPE_MASK, "C", nil))
        let previous = uselocale(c)
        defer { uselocale(previous); freelocale(c) }
        return try body(c)
    }

    private static func flaggedZip(named name: String) -> Data {
        func le16(_ v: Int) -> Data { Data([UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)]) }
        func le32(_ v: Int) -> Data { le16(v & 0xFFFF) + le16(v >> 16 & 0xFFFF) }
        let bytes = Data(name.utf8)
        let common = le16(20) + le16(0x0800) + le16(0) + le16(0) + le16(0x21)
            + le32(0) + le32(0) + le32(0) + le16(bytes.count) + le16(0)
        let local = le32(0x0403_4B50) + common + bytes
        let central = le32(0x0201_4B50) + le16(0x031E) + common + le16(0) + le16(0) + le16(0) + le32(0o100644 << 16) + le32(0) + bytes
        let end = le32(0x0605_4B50) + le16(0) + le16(0) + le16(1) + le16(1) + le32(central.count) + le32(local.count) + le16(0)
        return local + central + end
    }
}

extension Data {
    mutating func replaceEvery(_ needle: String, with replacement: String) {
        replaceEvery(needle, with: Data(replacement.utf8))
    }

    mutating func replaceEvery(_ needle: String, with replacement: Data) {
        let pattern = Data(needle.utf8)
        precondition(pattern.count == replacement.count, "the patch has to be the same length")
        var index = startIndex
        while index + pattern.count <= endIndex {
            if self[index ..< index + pattern.count] == pattern {
                replaceSubrange(index ..< index + pattern.count, with: replacement)
                index += pattern.count
            } else {
                index += 1
            }
        }
    }
}

@Suite("Compression choices", .serialized)
struct CompressionChoiceTests {
    @Test
    func `Every offered writer round trips file content and a directory`() throws {
        for format in ArchiveFormat.allCases {
            try withScratch { scratch in
                let archive = scratch.appendingPathComponent("roundtrip." + format.filenameExtension)
                let payload = samplePayload(byteCount: 32000)
                try writeArchive(archive, format: format) { writer in
                    try writer.addDirectory("folder")
                    try writer.addData("folder/data.bin", payload, mode: 0o755)
                }
                try readArchive(archive) { reader in
                    var sawFile = false, sawDirectory = false
                    while let entry = try reader.next() {
                        if entry.kind == .directory { sawDirectory = true }
                        if entry.relativePath == "folder/data.bin" {
                            sawFile = true
                            #expect(try reader.data() == payload, "\(format)")
                        }
                    }
                    #expect(sawFile && sawDirectory, "\(format)")
                }
            }
        }
    }

    @Test
    func `ZIP choices produce the declared storage method and readable data`() throws {
        for mode in ZipCompression.allCases {
            try withScratch { scratch in
                let archive = scratch.appendingPathComponent("mode.zip")
                let payload = samplePayload(byteCount: 60000)
                try writeArchive(archive, zipCompression: mode) { try $0.addData("data.bin", payload) }
                let bytes = try Data(contentsOf: archive)
                #expect(Array(bytes.prefix(4)) == [0x50, 0x4B, 0x03, 0x04])
                #expect(bytes[8] == (mode == .store ? 0 : 8) && bytes[9] == 0)
                try readArchive(archive) { reader in
                    _ = try reader.next()
                    #expect(try reader.data() == payload)
                }
            }
        }
    }
}
