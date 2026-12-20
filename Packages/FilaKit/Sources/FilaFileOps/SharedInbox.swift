import Darwin
import FilaProtocol
import Foundation

public enum SharedInbox {
    public static func containerURL(in bundle: Bundle = .main) -> URL? {
        var candidates: [String] = []
        if let configured = bundle.object(forInfoDictionaryKey: "FilaAppGroupIdentifier") as? String,
           !configured.isEmpty, !configured.contains("$(")
        {
            candidates.append(configured)
        }
        if let profileURL = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
           let data = try? Data(contentsOf: profileURL)
        {
            for group in provisioningGroupIdentifiers(from: data) where !candidates.contains(group) {
                candidates.append(group)
            }
        }
        for identifier in candidates {
            if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier) {
                return url
            }
        }
        return nil
    }

    public static func provisioningGroupIdentifiers(from profileData: Data) -> [String] {
        let openTag = Data("<plist".utf8)
        let closeTag = Data("</plist>".utf8)
        guard let start = profileData.range(of: openTag)?.lowerBound,
              let end = profileData.range(of: closeTag, in: start ..< profileData.endIndex)?.upperBound
        else { return [] }
        let plistData = profileData.subdata(in: start ..< end)
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String]
        else { return [] }
        return groups.filter { !$0.isEmpty && !$0.contains("$(") }
    }

    /// App-owned folder inside `Documents` for drained Share Sheet arrivals.
    /// iOS sandbox reserves `Documents/Inbox` as read/unlink-only (denying creation and writes with `EPERM`).
    public static let localDirectoryName = "Shared Inbox"

    public static func directory(in group: URL) throws -> URL {
        try directory(named: "Inbox", in: group, mode: 0o700)
    }

    public static func localDirectory(in documents: URL) throws -> URL {
        try directory(named: localDirectoryName, in: documents, mode: 0o755)
    }

    private static func directory(named name: String, in parent: URL, mode: mode_t) throws -> URL {
        let parent = try FilaPath.resolve(parent.path)
        let inbox = URL(fileURLWithPath: parent).appendingPathComponent(name, isDirectory: true)
        let operations = FileOperations(bootstrapRoot: parent)
        var status = stat()
        if lstat(inbox.path, &status) != 0 {
            guard errno == ENOENT else { throw FilaFailure(errno: errno, path: inbox.path) }
            do { try operations.create(.directory, at: inbox.path, mode: mode) }
            catch let error as FilaFailure where error.systemError == EEXIST {}
        }
        guard lstat(inbox.path, &status) == 0 else {
            throw FilaFailure(errno: errno, path: inbox.path)
        }
        guard status.st_mode & S_IFMT == S_IFDIR else {
            throw FilaFailure(errno: EINVAL, path: inbox.path)
        }
        return inbox
    }

    public static func sanitizedName(_ suggestedName: String?, fallback: String) -> String {
        func clean(_ raw: String) -> String? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let replaced = String(trimmed.map { $0 == "/" || $0 == "\0" ? "-" : $0 })
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !replaced.isEmpty, replaced != ".", replaced != ".." else { return nil }
            return replaced
        }
        if let suggestedName, let cleaned = clean(suggestedName) { return cleaned }
        if let cleaned = clean(fallback) { return cleaned }
        return "Untitled"
    }

    @discardableResult
    public static func save(
        _ source: URL,
        suggestedName: String?,
        in inbox: URL,
        preferredExtension: String? = nil,
    ) throws -> URL {
        var status = stat()
        guard lstat(inbox.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else {
            throw FilaFailure(errno: EINVAL)
        }
        var name = (suggestedName ?? source.lastPathComponent) as NSString
        guard name.lastPathComponent == name as String, name.length > 0,
              name as String != ".", name as String != "..", !(name as String).utf8.contains(0)
        else { throw FilaFailure(errno: EINVAL) }
        if name.pathExtension.isEmpty {
            let ext = !source.pathExtension.isEmpty ? source.pathExtension : (preferredExtension ?? "")
            if !ext.isEmpty, !ext.contains("/"), !ext.utf8.contains(0) {
                name = ((name as String) + "." + ext) as NSString
            }
        }
        let resolvedSource = try resolveSource(source)
        var sourceStatus = stat()
        guard lstat(resolvedSource.path, &sourceStatus) == 0 else { throw FilaFailure(errno: errno, path: resolvedSource.path) }
        let isDirectory = sourceStatus.st_mode & S_IFMT == S_IFDIR
        let operations = FileOperations(bootstrapRoot: inbox.path)
        for index in 0 ..< 1000 {
            let suffix = name.pathExtension.isEmpty ? "" : "." + name.pathExtension
            let candidate = index == 0 ? name as String : "\(name.deletingPathExtension) (\(index))\(suffix)"
            let destination = inbox.appendingPathComponent(candidate)
            if lstat(destination.path, &status) == 0 { continue }
            guard errno == ENOENT else { throw FilaFailure(errno: errno) }
            do {
                if isDirectory {
                    try copyDirectory(at: resolvedSource, to: destination, in: inbox)
                } else {
                    try operations.copyRegularFile(at: resolvedSource.path, to: destination.path)
                }
                return destination
            } catch let error as FilaFailure where error.systemError == EEXIST { continue }
        }
        throw FilaFailure(errno: EEXIST)
    }

    @discardableResult
    public static func drain(from sourceInbox: URL, into destinationInbox: URL) throws -> Int {
        var status = stat()
        guard lstat(sourceInbox.path, &status) == 0 else {
            throw FilaFailure(errno: errno, path: sourceInbox.path)
        }
        guard status.st_mode & S_IFMT == S_IFDIR else {
            throw FilaFailure(errno: EINVAL, path: sourceInbox.path)
        }
        guard lstat(destinationInbox.path, &status) == 0 else {
            throw FilaFailure(errno: errno, path: destinationInbox.path)
        }
        guard status.st_mode & S_IFMT == S_IFDIR else {
            throw FilaFailure(errno: EINVAL, path: destinationInbox.path)
        }
        if let resolvedSource = try? FilaPath.resolve(sourceInbox.path),
           let resolvedDestination = try? FilaPath.resolve(destinationInbox.path),
           resolvedSource == resolvedDestination
        {
            return 0
        }
        guard let directory = opendir(sourceInbox.path) else { throw FilaFailure(errno: errno, path: sourceInbox.path) }
        defer { closedir(directory) }
        var entries: [String] = []
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." || name.hasPrefix(".fila-provider-") { continue }
            entries.append(name)
        }
        entries.sort()
        var moved = 0
        for entryName in entries {
            let source = sourceInbox.appendingPathComponent(entryName)
            var entryStatus = stat()
            guard lstat(source.path, &entryStatus) == 0 else { continue }
            let kind = entryStatus.st_mode & S_IFMT
            guard kind == S_IFREG || kind == S_IFDIR else { continue }
            if moveEntry(source, named: entryName, isDirectory: kind == S_IFDIR, into: destinationInbox) {
                moved += 1
            }
        }
        return moved
    }

    private static func resolveSource(_ source: URL) throws -> URL {
        var status = stat()
        guard lstat(source.path, &status) == 0 else { throw FilaFailure(errno: errno, path: source.path) }
        if status.st_mode & S_IFMT == S_IFLNK {
            return source.resolvingSymlinksInPath()
        }
        return source
    }

    private static func copyDirectory(at source: URL, to destination: URL, in inbox: URL) throws {
        let temporary = inbox.appendingPathComponent(".fila-provider-" + UUID().uuidString)
        do {
            try FileManager.default.copyItem(at: source, to: temporary)
            guard renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
                let code = errno
                try? FileManager.default.removeItem(at: temporary)
                throw FilaFailure(errno: code, path: destination.path)
            }
        } catch let failure as FilaFailure {
            try? FileManager.default.removeItem(at: temporary)
            throw failure
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    private static func moveEntry(_ source: URL, named entryName: String, isDirectory: Bool, into destinationInbox: URL) -> Bool {
        let nsName = entryName as NSString
        let suffix = nsName.pathExtension.isEmpty ? "" : "." + nsName.pathExtension
        var status = stat()
        for index in 0 ..< 1000 {
            let candidate = index == 0 ? entryName : "\(nsName.deletingPathExtension) (\(index))\(suffix)"
            let destination = destinationInbox.appendingPathComponent(candidate)
            if lstat(destination.path, &status) == 0 { continue }
            guard errno == ENOENT else { return false }
            if renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 {
                return true
            }
            let code = errno
            if code == EEXIST { continue }
            if code == EXDEV || code == ENOTSUP || code == EPERM || code == EACCES {
                do {
                    _ = try save(source, suggestedName: candidate, in: destinationInbox)
                    if isDirectory {
                        try? FileManager.default.removeItem(at: source)
                    } else {
                        _ = unlink(source.path)
                    }
                    return true
                } catch {
                    return false
                }
            }
            return false
        }
        return false
    }
}
