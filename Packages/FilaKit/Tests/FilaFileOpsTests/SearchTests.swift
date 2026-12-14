import Darwin
@testable import FilaFileOps
@testable import FilaProtocol
import Foundation
import Testing

@Suite("Search")
struct SearchTests {
    let scratch = Scratch()
    let operations = FileOperations(bootstrapRoot: "")

    struct Found {
        var matches: [SearchMatch], limits: SearchLimits, outcome: FilaFailure
        var names: [String] { matches.map(\.node.name).sorted() }
    }

    private func search(_ query: SearchQuery, in roots: [String]? = nil) -> Found {
        let job = FileJob(request: JobRequest(kind: .search, sources: roots ?? [scratch.root], query: query), operations: operations)
        var matches: [SearchMatch] = [], limits: SearchLimits = []
        let outcome = job.run(report: { _ in }) { batch in
            #expect(batch.matches.count <= FilaProtocol.searchBatchMatchCount)
            matches.append(contentsOf: batch.matches); limits = batch.limits
        }
        return Found(matches: matches, limits: limits, outcome: outcome)
    }

    @Test
    func `A match several levels down is found, with the directory it was in`() {
        scratch.directory("a/b/c/d/e")
        scratch.file("a/b/c/d/e/needle.plist", contents: "payload")
        scratch.file("a/b/decoy.txt")
        let found = search(SearchQuery(text: "needle"))
        #expect(found.outcome.code == .success && found.limits == [] && found.matches.count == 1)
        #expect(found.matches.first?.path == scratch.path("a/b/c/d/e/needle.plist"))
        #expect(found.matches.first?.directory == scratch.path("a/b/c/d/e"))
        #expect(found.matches.first?.node.kind == .regular && found.matches.first?.node.size == 7)
    }

    @Test
    func `Every root given is searched, and the cap spans all of them`() {
        scratch.directory("left"); scratch.directory("right")
        scratch.file("left/needle.txt"); scratch.file("right/needle.txt"); scratch.file("needle.txt")
        let found = search(SearchQuery(text: "needle"), in: [scratch.path("left"), scratch.path("right")])
        #expect(found.outcome.code == .success && found.names == ["needle.txt", "needle.txt"])
    }

    @Test
    func `A root that cannot be opened fails the search — the user named it`() {
        #expect(search(SearchQuery(text: "needle"), in: [scratch.path("nowhere")]).outcome.code == .notFound)
    }

    @Test
    func `An empty query is refused rather than matching everything`() {
        scratch.file("anything.txt")
        #expect(search(SearchQuery(text: "")).outcome.code == .invalidRequest)
    }

    @Test
    func `Case folding is the default, and the switch turns it off`() {
        scratch.file("Info.plist"); scratch.file("info.txt")
        #expect(search(SearchQuery(text: "info")).names == ["Info.plist", "info.txt"])
        #expect(search(SearchQuery(text: "info", isCaseSensitive: true)).names == ["info.txt"])
        #expect(search(SearchQuery(text: "Info", isCaseSensitive: true)).names == ["Info.plist"])
    }

    @Test
    func `A substring matches anywhere in the name, a glob matches all of it`() {
        scratch.file("Info.plist"); scratch.file("plist.txt")
        #expect(search(SearchQuery(text: "plist")).names == ["Info.plist", "plist.txt"])
        #expect(search(SearchQuery(text: "*.plist", isGlob: true)).names == ["Info.plist"])
        #expect(search(SearchQuery(text: "*.PLIST", isGlob: true)).names == ["Info.plist"])
        #expect(search(SearchQuery(text: "*.PLIST", isCaseSensitive: true, isGlob: true)).names == [])
    }

    @Test
    func `Hidden entries are matched and walked into only when asked for`() {
        scratch.directory(".config/deep")
        scratch.file(".config/deep/token.txt"); scratch.file(".token.txt"); scratch.file("token.txt")
        #expect(search(SearchQuery(text: "token")).names == ["token.txt"])
        #expect(search(SearchQuery(text: "token", includesHidden: true)).names == [".token.txt", "token.txt", "token.txt"])
    }

    @Test
    func `A symlink loop that would hang a following walk does not`() {
        scratch.directory("tree/inner")
        scratch.file("tree/inner/needle.txt")
        scratch.link("tree/inner/loop", to: scratch.path("tree"))
        scratch.link("tree/self", to: scratch.root)
        scratch.link("tree/needle.lnk", to: "inner/needle.txt")
        let found = search(SearchQuery(text: "needle"))
        #expect(found.outcome.code == .success && found.limits == [] && found.names == ["needle.lnk", "needle.txt"])
        let link = found.matches.first { $0.node.kind == .symbolicLink }
        #expect(link?.node.link?.target == "inner/needle.txt" && link?.node.link?.resolvedKind == .regular)
    }

    @Test(.enabled(if: getuid() != 0, "root can read a mode-000 directory"))
    func `A directory the walk cannot read is skipped and reported, not fatal`() {
        scratch.directory("open"); scratch.file("open/needle.txt")
        let closed = scratch.directory("closed"); scratch.file("closed/needle.txt")
        #expect(chmod(closed, 0) == 0)
        defer { chmod(closed, 0o755) }
        let found = search(SearchQuery(text: "needle"))
        #expect(found.outcome.code == .success && found.names == ["needle.txt"] && found.limits == .unreadable)
    }

    @Test
    func `A branch deeper than the limit is left unwalked and said so`() {
        scratch.file("shallow-needle.txt")
        let relative = Array(repeating: "deep", count: FilaProtocol.searchDepthLimit + 1).joined(separator: "/")
        scratch.directory(relative); scratch.file(relative + "/deep-needle.txt")
        let found = search(SearchQuery(text: "needle"))
        #expect(found.outcome.code == .success && found.names == ["shallow-needle.txt"] && found.limits == .depth)
    }

    @Test
    func `The result cap is reported, not applied in silence`() {
        scratch.directory("full")
        for index in 0 ..< FilaProtocol.searchResultLimit + 10 { scratch.file("full/hit-\(index)") }
        let found = search(SearchQuery(text: "hit-"), in: [scratch.path("full"), scratch.path("nowhere")])
        #expect(found.outcome.code == .success && found.matches.count == FilaProtocol.searchResultLimit && found.limits == .resultCount)
    }

    @Test
    func `Cancelling stops the walk between entries, not between directories`() {
        for index in 0 ..< 2000 { scratch.file("entry-\(index).txt") }
        let job = FileJob(request: JobRequest(kind: .search, sources: [scratch.root], query: SearchQuery(text: "entry-")), operations: operations)
        var matches: [SearchMatch] = []
        let outcome = job.run(report: { _ in }) { batch in
            matches.append(contentsOf: batch.matches)
            if !matches.isEmpty { job.cancel() }
        }
        #expect(outcome.code == .cancelled && !matches.isEmpty && matches.count < 2000)
    }

    @Test
    func `Progress counts the entries looked at and names the directory`() {
        scratch.directory("folder")
        for index in 0 ..< 200 { scratch.file("folder/entry-\(index).txt") }
        var last = JobProgress(bytesDone: 0, bytesTotal: 0, itemsDone: 0, itemsTotal: 0, currentPath: "")
        _ = FileJob(request: JobRequest(kind: .search, sources: [scratch.root], query: SearchQuery(text: "nothing-here")), operations: operations).run { last = $0 }
        #expect(last.itemsDone == 201 && last.bytesDone == 0 && last.fraction == nil && last.currentPath.hasPrefix(scratch.root))
    }
}
