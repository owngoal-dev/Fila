import Darwin
import FilaProtocol
import Foundation

public final class DirectoryListing {
    public let path: String
    public private(set) var lastUsed = Date()
    private var handle: UnsafeMutablePointer<DIR>?

    public init(path: String) throws {
        let resolved = try FilaPath.canonical(path)
        guard let handle = opendir(resolved) else { throw FilaFailure(errno: Darwin.errno, path: resolved) }
        self.path = resolved
        self.handle = handle
    }

    public func nextPage(limit: Int = FilaProtocol.directoryPageEntryCount) throws -> (entries: [FileNode], isFinal: Bool) {
        lastUsed = Date()
        guard let handle else { return ([], true) }
        let descriptor = dirfd(handle)

        var entries: [FileNode] = []
        entries.reserveCapacity(limit)
        while entries.count < limit {
            Darwin.errno = 0
            guard let record = readdir(handle) else {
                let code = Darwin.errno
                guard code == 0 else { throw FilaFailure(errno: code, path: path) }
                return (entries, true)
            }
            guard let child = filaChild(record, in: descriptor) else { continue }
            entries.append(FileNode(name: child.name, metadata: child.metadata, at: descriptor, named: child.name))
        }
        return (entries, false)
    }

    public func close() {
        guard let handle else { return }
        closedir(handle)
        self.handle = nil
    }

    deinit { close() }
}

func filaChild(_ record: UnsafeMutablePointer<dirent>, in directory: Int32) -> (name: String, metadata: stat)? {
    let name = filaEntryName(record)
    let text = String(cString: name)
    guard text != ".", text != ".." else { return nil }
    var metadata = stat()
    guard fstatat(directory, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
    return (text, metadata)
}

public final class ListingRegistry {
    private var listings: [UInt64: DirectoryListing] = [:]
    private var nextIdentifier: UInt64 = 1

    public init() {}

    public var count: Int { listings.count }

    public func page(
        directory: String,
        cursor: UInt64,
        limit: Int = FilaProtocol.directoryPageEntryCount,
    ) throws -> (entries: [FileNode], cursor: UInt64) {
        closeIdleListings()
        let resolved = try FilaPath.canonical(directory)

        let identifier: UInt64
        let listing: DirectoryListing
        if cursor == 0 {
            listing = try DirectoryListing(path: resolved)
            evictOldestIfFull()
            identifier = nextIdentifier
            nextIdentifier &+= 1
            listings[identifier] = listing
        } else {
            guard let existing = listings[cursor], existing.path == resolved else {
                throw FilaFailure(code: .invalidRequest, systemError: ESTALE, path: directory)
            }
            identifier = cursor
            listing = existing
        }

        let page = try listing.nextPage(limit: limit)
        guard !page.isFinal else {
            listing.close()
            listings[identifier] = nil
            return (page.entries, 0)
        }
        return (page.entries, identifier)
    }

    public func close(cursor: UInt64) {
        listings.removeValue(forKey: cursor)?.close()
    }

    public func closeAll() {
        for listing in listings.values { listing.close() }
        listings.removeAll()
    }

    private func closeIdleListings() {
        let now = Date()
        for (identifier, listing) in listings
            where now.timeIntervalSince(listing.lastUsed) > FilaProtocol.listingIdleTimeoutSeconds
        {
            listing.close()
            listings[identifier] = nil
        }
    }

    private func evictOldestIfFull() {
        while listings.count >= FilaProtocol.concurrentListingsPerPeer {
            guard let oldest = listings.min(by: { $0.value.lastUsed < $1.value.lastUsed }) else { return }
            oldest.value.close()
            listings[oldest.key] = nil
        }
    }
}
