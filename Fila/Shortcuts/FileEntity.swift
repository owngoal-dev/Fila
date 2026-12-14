import AppIntents
import FilaProtocol
import Foundation

@available(iOS 16.0, *)
struct FileEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation { TypeDisplayRepresentation(name: "File") }
    static var defaultQuery = FileEntityQuery()

    var id: String { path }

    @Property(title: "Path") var path: String
    @Property(title: "Name") var name: String
    @Property(title: "Is Folder") var isFolder: Bool
    @Property(title: "Size") var size: Int
    @Property(title: "Date Modified") var modified: Date
    @Property(title: "Date Created") var created: Date
    @Property(title: "Permissions") var permissions: String
    @Property(title: "Owner ID") var ownerID: Int
    @Property(title: "Group ID") var groupID: Int
    @Property(title: "Link Target") var linkTarget: String?

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(path)")
    }

    init(path: String, node: FileNode) {
        self.path = path
        name = node.name.isEmpty ? (path as NSString).lastPathComponent : node.name
        isFolder = node.isNavigable
        size = Int(node.size)
        modified = Date(timeIntervalSince1970: node.modified)
        created = Date(timeIntervalSince1970: node.created)
        permissions = String(format: "%04o", node.mode & 0o7777)
        ownerID = Int(node.ownerID)
        groupID = Int(node.groupID)
        linkTarget = node.link?.target
    }

    init(_ details: FileDetails) { self.init(path: details.path, node: details.node) }

    init(directory: String, node: FileNode) {
        self.init(path: directory == "/" ? "/" + node.name : directory + "/" + node.name, node: node)
    }
}

@available(iOS 16.0, *)
struct FileEntityQuery: EntityQuery {
    @MainActor
    func entities(for identifiers: [String]) async throws -> [FileEntity] {
        _ = try await IntentSupport.session()
        var found: [FileEntity] = []
        for identifier in identifiers {
            guard let path = try? IntentSupport.path(identifier),
                  let details = try? await IntentSupport.details(of: path) else { continue }
            found.append(FileEntity(details))
        }
        return found
    }
}
