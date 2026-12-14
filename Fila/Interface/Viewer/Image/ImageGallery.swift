import FilaFormats
import FilaProtocol
import Foundation

struct ImageGallery: Sendable {
    let directory: String
    let names: [String]
    var index: Int

    func path(at index: Int) -> String {
        directory == "/" ? "/" + names[index] : directory + "/" + names[index]
    }

    static func collect(_ nodes: [FileNode], in directory: String, around name: String) async -> ImageGallery? {
        guard FileFormat.detect(name: name) == .image else { return nil }
        return await Task.detached(priority: .userInitiated) {
            let names = nodes.compactMap { node -> String? in
                let kind = node.kind == .symbolicLink ? node.link?.resolvedKind : node.kind
                return kind == .regular && FileFormat.detect(name: node.name) == .image ? node.name : nil
            }
            guard names.count > 1, let index = names.firstIndex(of: name) else { return nil }
            return ImageGallery(directory: directory, names: names, index: index)
        }.value
    }
}
