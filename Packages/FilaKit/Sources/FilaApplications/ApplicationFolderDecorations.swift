import FilaBackendKit
import FilaClient
import FilaProtocol
import Foundation

public enum ApplicationFolderDecorations {
    static let dataRoot = "/var/mobile/Containers/Data/Application"
    static let pluginKitRoot = "/var/mobile/Containers/Data/PluginKitPlugin"
    static let bundleRoot = ApplicationCatalog.bundleRoot
    static let groupRoot = "/var/mobile/Containers/Shared/AppGroup"
    private static let containerRoots = [dataRoot, pluginKitRoot, bundleRoot, groupRoot]
    private static let identifiers = IdentifierCache()

    static func decorates(_ directory: String, entries: [(name: String, isDirectory: Bool)]) -> Bool {
        containerRoots.contains(displayPath(directory))
            || entries.contains {
                $0.isDirectory && $0.name.utf8.count > 4
                    && $0.name.range(of: ".app", options: [.anchored, .backwards, .caseInsensitive]) != nil
            }
    }

    static func load(
        in directory: String,
        entries: [(name: String, isDirectory: Bool)],
        apps: [InstalledApp],
        read: (String) async throws -> Data,
    ) async -> [String: FolderDecoration] {
        guard decorates(directory, entries: entries) else { return [:] }
        let root = displayPath(directory)
        var result = presentations(for: apps).reduce(into: [String: FolderDecoration]()) { matches, entry in
            let url = URL(fileURLWithPath: entry.key, isDirectory: true)
            guard url.deletingLastPathComponent().path == root else { return }
            matches[url.lastPathComponent] = entry.value
        }
        guard containerRoots.contains(root) else { return result }
        let byIdentifier = Dictionary(apps.map { ($0.bundleIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in entries where entry.isDirectory && result[entry.name] == nil {
            guard !Task.isCancelled else { return result }
            guard let identifier = await containerIdentifier(at: root + "/" + entry.name, read: read) else { continue }
            let owner = byIdentifier[identifier]
            let usesIdentifierAsTitle = root == groupRoot || root == pluginKitRoot
            result[entry.name] = FolderDecoration(
                name: owner?.name ?? (usesIdentifierAsTitle ? identifier : InstalledApp.name(identifier: identifier)),
                detail: owner == nil && !usesIdentifierAsTitle ? identifier : nil,
                applicationIdentifier: owner?.bundleIdentifier ?? (usesIdentifierAsTitle ? nil : identifier),
            )
        }
        return result
    }

    private static func containerIdentifier(at path: String, read: (String) async throws -> Data) async -> String? {
        if let cached = identifiers[path] { return cached }
        let data: Data
        do {
            data = try await read(path + "/.com.apple.mobile_container_manager.metadata.plist")
        } catch let failure as FilaFailure where [ENOENT, ENOTDIR, EACCES, EPERM].contains(failure.systemError) {
            identifiers[path] = .some(nil)
            return nil
        } catch {
            return nil
        }
        let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        let identifier = (plist?["MCMMetadataIdentifier"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        identifiers[path] = .some(identifier)
        return identifier
    }

    static func lookup(for apps: [InstalledApp]) -> (String) -> FolderDecoration? {
        let table = presentations(for: apps)
        return { table[displayPath($0)] }
    }

    private static func presentations(for apps: [InstalledApp]) -> [String: FolderDecoration] {
        var matches: [String: [(app: InstalledApp, group: String?)]] = [:]
        for app in apps {
            var containers: [(path: String, group: String?)] = [(app.bundlePath, nil)]
            let bundleContainer = URL(fileURLWithPath: displayPath(app.bundlePath)).deletingLastPathComponent()
            if bundleContainer.deletingLastPathComponent().path == bundleRoot {
                containers.append((bundleContainer.path, nil))
            }
            if let dataPath = app.dataPath { containers.append((dataPath, nil)) }
            containers += app.groupPaths.map { ($0.value, $0.key) }
            for container in containers {
                matches[displayPath(container.path), default: []].append((app, container.group))
            }
        }
        return matches.mapValues { owners in
            let names = Set(owners.map(\.app.name)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            let groups = Set(owners.compactMap(\.group)).sorted()
            let identifiers = Set(owners.map(\.app.bundleIdentifier))
            return FolderDecoration(
                name: (groups.isEmpty ? names : groups).joined(separator: ", "),
                detail: groups.isEmpty ? nil : names.joined(separator: ", "),
                applicationIdentifier: identifiers.count == 1 ? identifiers.first : nil,
            )
        }
    }

    static func displayPath(_ path: String) -> String {
        let path = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
        return path.hasPrefix("/private/var/") ? String(path.dropFirst("/private".count)) : path
    }

    private final class IdentifierCache: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: String?] = [:]
        subscript(path: String) -> String?? {
            get { lock.lock(); defer { lock.unlock() }; return values[path] }
            set { lock.lock(); values[path] = newValue; lock.unlock() }
        }
    }
}
