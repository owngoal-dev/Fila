import Darwin
import FilaFileOps
import FilaProtocol
import Foundation
import Testing

@Suite("Shared Inbox")
struct SharedInboxTests {
    @Test
    func `Imports preserve existing names and source bytes`() throws {
        let scratch = Scratch()
        let group = URL(fileURLWithPath: scratch.directory("group"))
        let source = URL(fileURLWithPath: scratch.path("example.txt"))
        try Data("first".utf8).write(to: source)
        let inbox = try SharedInbox.directory(in: group)
        try SharedInbox.save(source, suggestedName: "example.txt", in: inbox)
        try Data("second".utf8).write(to: source)
        try SharedInbox.save(source, suggestedName: "example.txt", in: inbox)
        #expect(try String(contentsOf: inbox.appendingPathComponent("example.txt"), encoding: .utf8) == "first")
        #expect(try String(contentsOf: inbox.appendingPathComponent("example (1).txt"), encoding: .utf8) == "second")
        #expect(try String(contentsOf: source, encoding: .utf8) == "second")
        #expect(throws: (any Error).self) { try SharedInbox.save(source, suggestedName: "../escape", in: inbox) }
    }

    @Test
    func `An Inbox symlink is not a writable destination`() throws {
        let scratch = Scratch()
        let group = URL(fileURLWithPath: scratch.directory("group"))
        let outside = scratch.directory("outside")
        #expect(symlink(outside, group.appendingPathComponent("Inbox").path) == 0)
        #expect(throws: (any Error).self) { try SharedInbox.directory(in: group) }
    }

    @Test
    func `Provisioning profile parser extracts App Group identifiers`() throws {
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Entitlements</key>
            <dict>
                <key>com.apple.security.application-groups</key>
                <array>
                    <string>group.team.fila</string>
                    <string>$(UNRESOLVED)</string>
                    <string></string>
                    <string>group.wiki.qaq.fila</string>
                </array>
            </dict>
        </dict>
        </plist>
        """
        var cms = Data([0x30, 0x82, 0x01, 0x00, 0x06, 0x09])
        cms.append(Data(plist.utf8))
        cms.append(Data([0x31, 0x00, 0xFF]))
        #expect(SharedInbox.provisioningGroupIdentifiers(from: cms) == ["group.team.fila", "group.wiki.qaq.fila"])
        #expect(SharedInbox.provisioningGroupIdentifiers(from: Data("not a profile".utf8)).isEmpty)
    }

    @Test
    func `Sanitized names handle slashes, blanks, and traversal`() {
        #expect(SharedInbox.sanitizedName("AC/DC - Back in Black", fallback: "track.m4a") == "AC-DC - Back in Black")
        #expect(SharedInbox.sanitizedName("   ", fallback: "track.m4a") == "track.m4a")
        #expect(SharedInbox.sanitizedName("..", fallback: "track.m4a") == "track.m4a")
        #expect(SharedInbox.sanitizedName(nil, fallback: "../") == "..-")
        #expect(SharedInbox.sanitizedName("a\0b", fallback: "track.m4a") == "a-b")
        #expect(SharedInbox.sanitizedName("", fallback: "..") == "Untitled")
    }

    @Test
    func `Saves directories and appends preferred extension when source has none`() throws {
        let scratch = Scratch()
        let inbox = try SharedInbox.directory(in: URL(fileURLWithPath: scratch.directory("group")))
        let raw = URL(fileURLWithPath: scratch.path("payload"))
        try Data("audio".utf8).write(to: raw)
        let savedFile = try SharedInbox.save(raw, suggestedName: "Track", in: inbox, preferredExtension: "m4a")
        #expect(savedFile.lastPathComponent == "Track.m4a")

        let folder = URL(fileURLWithPath: scratch.directory("album"))
        try Data("one".utf8).write(to: folder.appendingPathComponent("One.m4a"))
        let savedFolder = try SharedInbox.save(folder, suggestedName: "Album", in: inbox)
        #expect(savedFolder.lastPathComponent == "Album")
        #expect(try String(contentsOf: savedFolder.appendingPathComponent("One.m4a"), encoding: .utf8) == "one")
    }

    @Test
    func `Drain moves files and folders with collision safety and skips staging temporaries`() throws {
        let scratch = Scratch()
        let shared = try SharedInbox.directory(in: URL(fileURLWithPath: scratch.directory("group")))
        let local = URL(fileURLWithPath: scratch.directory("local-inbox"))
        try Data("existing".utf8).write(to: local.appendingPathComponent("song.m4a"))
        try Data("incoming".utf8).write(to: shared.appendingPathComponent("song.m4a"))
        try Data("other".utf8).write(to: shared.appendingPathComponent("track2.m4a"))
        try Data("temp".utf8).write(to: shared.appendingPathComponent(".fila-provider-in-flight"))
        let subdir = shared.appendingPathComponent("Album", isDirectory: true)
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true)
        try Data("nested".utf8).write(to: subdir.appendingPathComponent("01.m4a"))

        let moved = try SharedInbox.drain(from: shared, into: local)
        #expect(moved == 3)
        #expect(try String(contentsOf: local.appendingPathComponent("song.m4a"), encoding: .utf8) == "existing")
        #expect(try String(contentsOf: local.appendingPathComponent("song (1).m4a"), encoding: .utf8) == "incoming")
        #expect(try String(contentsOf: local.appendingPathComponent("track2.m4a"), encoding: .utf8) == "other")
        #expect(try String(contentsOf: local.appendingPathComponent("Album/01.m4a"), encoding: .utf8) == "nested")
        #expect(FileManager.default.fileExists(atPath: shared.appendingPathComponent(".fila-provider-in-flight").path))
        #expect(!FileManager.default.fileExists(atPath: shared.appendingPathComponent("song.m4a").path))
        #expect(try SharedInbox.drain(from: local, into: local) == 0)
    }

    @Test
    func `Local inbox uses a writable Documents subfolder and refuses symlinks`() throws {
        let scratch = Scratch()
        let documents = URL(fileURLWithPath: scratch.directory("Documents"))
        let local = try SharedInbox.localDirectory(in: documents)
        #expect(local.lastPathComponent == SharedInbox.localDirectoryName)
        #expect(local.lastPathComponent != "Inbox")
        #expect(FileManager.default.fileExists(atPath: local.path))

        let shared = try SharedInbox.directory(in: URL(fileURLWithPath: scratch.directory("group")))
        try Data("hello".utf8).write(to: shared.appendingPathComponent("note.txt"))
        #expect(try SharedInbox.drain(from: shared, into: local) == 1)
        #expect(try String(contentsOf: local.appendingPathComponent("note.txt"), encoding: .utf8) == "hello")

        let tainted = URL(fileURLWithPath: scratch.directory("tainted-documents"))
        let outside = scratch.directory("outside")
        #expect(symlink(outside, tainted.appendingPathComponent(SharedInbox.localDirectoryName).path) == 0)
        #expect(throws: (any Error).self) { try SharedInbox.localDirectory(in: tainted) }
    }

    @Test
    func `Drain reports ENOENT for missing directories and EINVAL for non-directories`() throws {
        let scratch = Scratch()
        let existing = try SharedInbox.directory(in: URL(fileURLWithPath: scratch.directory("group")))
        let missing = URL(fileURLWithPath: scratch.path("does-not-exist"))
        let missingError = #expect(throws: FilaFailure.self) {
            try SharedInbox.drain(from: existing, into: missing)
        }
        #expect(missingError?.systemError == ENOENT)
        #expect(missingError?.path == missing.path)

        let regularFile = URL(fileURLWithPath: scratch.file("not-a-dir", contents: "x"))
        let nonDirError = #expect(throws: FilaFailure.self) {
            try SharedInbox.drain(from: existing, into: regularFile)
        }
        #expect(nonDirError?.systemError == EINVAL)
        #expect(nonDirError?.path == regularFile.path)
    }
}
