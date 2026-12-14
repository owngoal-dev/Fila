@testable import FilaApplications
import Foundation
import Testing

@Suite("IPA manifest")
struct IPAManifestTests {
    @Test
    func `One Info.plist names the package`() async throws {
        try await Self.withIPA([("Payload/A.app/Info.plist", Self.plist("com.example.game", name: "Game")), ("Payload/A.app/A", Data("binary".utf8))]) { url in
            let manifest = try await IPAInstaller.manifest(ofIPAAt: url)
            #expect(manifest.bundleID == "com.example.game" && manifest.displayName == "Game")
        }
    }

    @Test(arguments: [
        "Payload/A.app/./Info.plist", "Payload/./A.app/Info.plist", "./Payload/A.app/Info.plist",
        "Payload//A.app/Info.plist", "payload/A.app/info.plist", "Payload/B.APP/INFO.PLIST",
    ])
    func `A second spelling of the Info.plist refuses the package`(second: String) async throws {
        try await Self.expectRefused([
            ("Payload/A.app/Info.plist", Self.plist("com.example.game", name: "Game")),
            (second, Self.plist("com.example.victim", name: "Victim")),
        ])
    }

    @Test(arguments: ["Payload/A.app/../B.app/Info.plist", "/Payload/A.app/Info.plist", "Payload/A.app/x/../../../etc"])
    func `A member that climbs or starts at the root refuses the package`(member: String) async throws {
        try await Self.expectRefused([("Payload/A.app/Info.plist", Self.plist("com.example.game", name: "Game")), (member, Data("x".utf8))])
    }

    @Test
    func `Placed components fold what open folds`() throws {
        #expect(try #require(IPAInstaller.placedComponents(of: "./Payload//A.app/./Info.plist")) == ["Payload", "A.app", "Info.plist"])
        #expect(IPAInstaller.placedComponents(of: "Payload/../Info.plist") == nil)
        #expect(IPAInstaller.placedComponents(of: "/Payload/A.app/Info.plist") == nil)
    }

    @Test
    func `Placed components split where the kernel splits`() throws {
        // "/" + combining mark is one Character, but the kernel splits on the byte.
        #expect(try #require(IPAInstaller.placedComponents(of: "Payload/\u{301}B.app/Info.plist")) == ["Payload", "\u{301}B.app", "Info.plist"])
        #expect(IPAInstaller.placedComponents(of: "Payload/A.app/../\u{301}x") == nil)
        #expect(IPAInstaller.placedComponents(of: "/\u{301}Payload/A.app/Info.plist") == nil)
    }

    @Test
    func `A second Info.plist behind a combining mark refuses the package`() async throws {
        try await Self.expectRefused([
            ("Payload/A.app/Info.plist", Self.plist("com.example.game", name: "Game")),
            ("Payload/\u{301}B.app/Info.plist", Self.plist("com.example.victim", name: "Victim")),
        ])
    }

    @Test(arguments: ["Payload/A.app/Info.plist", "Payload/B.app/Info.plist"])
    func `An Info.plist missing from the central directory refuses the package`(hidden: String) async throws {
        try await Self.expectRefused([
            (hidden, Self.plist("com.example.victim", name: "Victim")),
            ("Payload/A.app/Info.plist", Self.plist("com.example.game", name: "Game")),
        ], localOnly: [0])
    }

    @Test
    func `A package read by its local headers alone names the same app`() async throws {
        try await Self.withIPA([("Payload/A.app/A", Data("binary".utf8)), ("Payload/A.app/Info.plist", Self.plist("com.example.game", name: "Game"))], localOnly: [0]) { url in
            let manifest = try await IPAInstaller.manifest(ofIPAAt: url)
            #expect(manifest.bundleID == "com.example.game")
        }
    }

    private static func expectRefused(_ members: [(String, Data)], localOnly: Set<Int> = []) async throws {
        try await withIPA(members, localOnly: localOnly) { url in
            await #expect(throws: PackageFailure.self) { try await IPAInstaller.manifest(ofIPAAt: url) }
        }
    }

    private static func withIPA(_ members: [(String, Data)], localOnly: Set<Int> = [], _ body: (URL) async throws -> Void) async throws {
        let url = try zip(members, localOnly: localOnly)
        defer { try? FileManager.default.removeItem(at: url) }
        try await body(url)
    }

    private static func plist(_ identifier: String, name: String) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": identifier, "CFBundleDisplayName": name], format: .xml, options: 0)
    }

    // Stored zip written verbatim so `.` components and local-only entries are not folded by libarchive.
    private static func zip(_ members: [(String, Data)], localOnly: Set<Int> = []) throws -> URL {
        var archive = Data()
        var central = Data()
        var listed: UInt16 = 0
        func put16(_ out: inout Data, _ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        func put32(_ out: inout Data, _ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        for (position, (name, data)) in members.enumerated() {
            let offset = UInt32(archive.count), nameBytes = Data(name.utf8), crc = crc32(data), size = UInt32(data.count), nameLen = UInt16(nameBytes.count)
            put32(&archive, 0x0403_4B50); put16(&archive, 20); put16(&archive, 0); put16(&archive, 0); put16(&archive, 0); put16(&archive, 0x21)
            put32(&archive, crc); put32(&archive, size); put32(&archive, size); put16(&archive, nameLen); put16(&archive, 0)
            archive.append(nameBytes); archive.append(data)
            guard !localOnly.contains(position) else { continue }
            listed += 1
            put32(&central, 0x0201_4B50); put16(&central, 0x031E); put16(&central, 20); put16(&central, 0); put16(&central, 0); put16(&central, 0); put16(&central, 0x21)
            put32(&central, crc); put32(&central, size); put32(&central, size); put16(&central, nameLen)
            put16(&central, 0); put16(&central, 0); put16(&central, 0); put16(&central, 0)
            put32(&central, UInt32(0o100644) << 16); put32(&central, offset); central.append(nameBytes)
        }
        let centralOffset = UInt32(archive.count)
        archive.append(central)
        put32(&archive, 0x0605_4B50); put16(&archive, 0); put16(&archive, 0); put16(&archive, listed); put16(&archive, listed)
        put32(&archive, UInt32(central.count)); put32(&archive, centralOffset); put16(&archive, 0)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fila-ipa-\(UUID().uuidString).ipa")
        try archive.write(to: url)
        return url
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0 ..< 8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return ~crc
    }
}
