import Darwin
import Dispatch
import FilaProtocol
import Foundation

/// Flat-memory non-following tree search (`readdir` + C-string match; `fstatat` only on match or `DT_UNKNOWN`).
final class TreeSearch {
    private let query: SearchQuery
    private let job: FileJob
    private let tally: JobTally
    private let deliver: (SearchBatch) -> Void
    private let needle: [CChar]
    private var batch: [SearchMatch] = []
    private var remaining = FilaProtocol.searchResultLimit
    private var lastDelivery = DispatchTime(uptimeNanoseconds: 1)
    private var limits: SearchLimits = []

    init(query: SearchQuery, job: FileJob, tally: JobTally, deliver: @escaping (SearchBatch) -> Void) {
        self.query = query
        self.job = job
        self.tally = tally
        self.deliver = deliver
        needle = Array(query.text.utf8CString)
        batch.reserveCapacity(FilaProtocol.searchBatchMatchCount)
    }

    func run(root: String) throws {
        guard remaining > 0 else {
            limits.insert(.resultCount)
            return
        }
        let start = try FilaPath.canonical(root)

        var stack: [(handle: UnsafeMutablePointer<DIR>, path: String)] = []
        defer { for level in stack { closedir(level.handle) } }

        func descend(into path: String) {
            guard stack.count < FilaProtocol.searchDepthLimit else {
                limits.insert(.depth)
                return
            }
            guard let handle = opendir(path) else {
                limits.insert(.unreadable)
                return
            }
            stack.append((handle, path))
            tally.beginItem(path)
        }

        guard let handle = opendir(start) else { throw FilaFailure(errno: Darwin.errno, path: start) }
        stack.append((handle, start))
        tally.beginItem(start)

        while let level = stack.last {
            if job.isCancelled { throw FilaFailure(code: .cancelled, path: level.path) }
            guard remaining > 0 else {
                limits.insert(.resultCount)
                return
            }

            Darwin.errno = 0
            guard let record = readdir(level.handle) else {
                if Darwin.errno != 0 { limits.insert(.unreadable) }
                closedir(level.handle)
                stack.removeLast()
                continue
            }

            let name = filaEntryName(record)
            if name.pointee == filaDot {
                let second = name.advanced(by: 1).pointee
                if second == 0 || (second == filaDot && name.advanced(by: 2).pointee == 0) { continue }
                if !query.includesHidden { continue }
            }
            tally.finishedItem()

            let descriptor = dirfd(level.handle)
            let type = record.pointee.d_type
            var metadata = stat()
            var isStated = false
            var isDirectory = type == UInt8(DT_DIR)
            if type == UInt8(DT_UNKNOWN) {
                isStated = fstatat(descriptor, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0
                isDirectory = isStated && metadata.st_mode & S_IFMT == S_IFDIR
            }

            if matches(name), isStated || fstatat(descriptor, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 {
                let text = String(cString: name)
                append(SearchMatch(directory: level.path, node: FileNode(name: text, metadata: metadata, at: descriptor, named: text)))
            }

            if isDirectory {
                descend(into: FilaPath.join(level.path, String(cString: name)))
            }
        }
    }

    private func matches(_ name: UnsafePointer<CChar>) -> Bool {
        needle.withUnsafeBufferPointer { pattern in
            guard let base = pattern.baseAddress else { return false }
            if query.isGlob {
                return fnmatch(base, name, query.isCaseSensitive ? 0 : FNM_CASEFOLD) == 0
            }
            return (query.isCaseSensitive ? strstr(name, base) : strcasestr(name, base)) != nil
        }
    }

    private func append(_ match: SearchMatch) {
        batch.append(match)
        remaining -= 1
        let now = DispatchTime.now()
        guard batch.count >= FilaProtocol.searchBatchMatchCount
            || now.uptimeNanoseconds &- lastDelivery.uptimeNanoseconds >= 100_000_000 else { return }
        flush(now)
    }

    func flush(_ now: DispatchTime = .now()) {
        lastDelivery = now
        deliver(SearchBatch(matches: batch, limits: limits))
        batch.removeAll(keepingCapacity: true)
    }
}

/// Points into `readdir`'s buffer without copying `dirent.d_name` (1 KiB per entry).
func filaEntryName(_ record: UnsafeMutablePointer<dirent>) -> UnsafePointer<CChar> {
    UnsafeRawPointer(record).advanced(by: filaEntryNameOffset).assumingMemoryBound(to: CChar.self)
}

private let filaEntryNameOffset = MemoryLayout<dirent>.offset(of: \dirent.d_name)!
private let filaDot = CChar(UInt8(ascii: "."))
