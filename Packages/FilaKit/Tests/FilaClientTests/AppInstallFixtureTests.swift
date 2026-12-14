import Darwin
@testable import FilaClient
import FilaFileOps
import FilaFormats
import FilaProtocol
import Foundation
import Testing

@Suite("App installation fixture")
struct AppInstallFixtureTests {
    @Test(arguments: [false, true])
    func `A RootHide fixture copies, archives and cleans up without importing runtime additions`(dangling: Bool) async throws {
        let scratch = LocalScratch()
        let bootstrap = scratch.directory("bootstrap"), bundle = scratch.directory("bootstrap/Applications/Fila.app")
        let workspace = scratch.directory("bootstrap/.fila-tmp/workspace"), payload = scratch.directory("bootstrap/.fila-tmp/workspace/Payload")
        let destination = payload + "/Fixture.app", operations = FileOperations(bootstrapRoot: bootstrap)
        scratch.file("bootstrap/keep", contents: "bootstrap sentinel")
        scratch.file("bootstrap/Applications/Fila.app/Fila", contents: "executable")
        scratch.file("bootstrap/Applications/Fila.app/Info.plist", contents: "original identity")
        scratch.directory("bootstrap/Applications/Fila.app/Frameworks/Example.framework")
        scratch.file("bootstrap/Applications/Fila.app/Frameworks/Example.framework/Example", contents: "framework")
        scratch.directory("bootstrap/Applications/Fila.app/PlugIns/Provider.appex")
        scratch.file("bootstrap/Applications/Fila.app/PlugIns/Provider.appex/Info.plist", contents: "real extension identity")
        try operations.setAttributes(AttributeChange(mode: 0o755), at: bundle + "/Fila")
        try operations.create(.symbolicLink(target: dangling ? scratch.path("missing") : bootstrap), at: bundle + "/.jbroot")
        try operations.create(.symbolicLink(target: "Fila"), at: bundle + "/internal-link")

        if !dangling {
            #expect(throws: FilaFailure(code: .protectedPath, path: bundle + "/.jbroot")) { try operations.resolveForDestruction(bundle + "/.jbroot") }
        }

        try operations.create(.directory, at: destination)
        let request = try await AppInstallFixture.copyRequest(from: URL(fileURLWithPath: bundle), to: URL(fileURLWithPath: destination), link: LocalFileService())
        try #require(FileJob(request: request, operations: operations).run(report: { _ in }).code == .success)
        #expect(!exists(destination + "/.jbroot") && !exists(destination + "/PlugIns"))
        #expect(try String(contentsOfFile: destination + "/Frameworks/Example.framework/Example", encoding: .utf8) == "framework")
        #expect(try operations.details(of: destination + "/Fila").node.mode & 0o777 == 0o755)
        #expect(try operations.details(of: destination + "/internal-link").node.kind == .symbolicLink)

        let ipa = workspace + "/Fixture.ipa"
        try #require(ArchiveJob(request: JobRequest(kind: .compress, sources: [payload], destination: ipa, archive: ArchiveOptions()), operations: operations).run(report: { _ in }).code == .success)
        let descriptor = try operations.open(ipa, flags: O_RDONLY, mode: 0)
        let entries = try { defer { close(descriptor) }; return try ArchiveReader.list(descriptor: descriptor) }()
        #expect(entries.contains { $0.declaredPath == "Payload/Fixture.app/Fila" })
        #expect(entries.contains { $0.declaredPath == "Payload/Fixture.app/Frameworks/Example.framework/Example" })
        #expect(!entries.contains { $0.declaredPath.split(separator: "/").contains(".jbroot") || $0.declaredPath.split(separator: "/").contains("PlugIns") })

        try #require(FileJob(request: JobRequest(kind: .delete, sources: [workspace]), operations: operations).run(report: { _ in }).code == .success)
        #expect(!exists(workspace) && exists(bundle + "/.jbroot"))
        #expect(try String(contentsOfFile: bundle + "/Info.plist", encoding: .utf8) == "original identity")
        #expect(try String(contentsOfFile: bundle + "/PlugIns/Provider.appex/Info.plist", encoding: .utf8) == "real extension identity")
        #expect(try String(contentsOfFile: bootstrap + "/keep", encoding: .utf8) == "bootstrap sentinel")
    }

    @Test
    func `A bundle without runtime additions includes every listing page`() async throws {
        let scratch = LocalScratch(), bundle = scratch.directory("Fila.app"), destination = scratch.directory("Fixture.app")
        let count = FilaProtocol.directoryPageEntryCount + 1
        for index in 0 ..< count { scratch.file("Fila.app/resource-\(index)") }
        let request = try await AppInstallFixture.copyRequest(from: URL(fileURLWithPath: bundle), to: URL(fileURLWithPath: destination), link: LocalFileService())
        #expect(request.sources.count == count)
        try #require(FileJob(request: request, operations: FileOperations(bootstrapRoot: "")).run(report: { _ in }).code == .success)
        for index in 0 ..< count { #expect(exists(destination + "/resource-\(index)")) }
    }
}
