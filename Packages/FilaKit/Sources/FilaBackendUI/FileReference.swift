#if canImport(UIKit)
    import FilaBackendKit
    import UIKit
    import UniformTypeIdentifiers

    public enum FileReference: Sendable, Hashable {
        case local(String)
        case remote(FileLocation)

        public var name: String {
            switch self {
            case let .local(path): (path as NSString).lastPathComponent
            case let .remote(location): location.path.name ?? location.path.description
            }
        }

        public func isAlreadyIn(_ folder: FileReference) -> Bool {
            switch (self, folder) {
            case let (.local(path), .local(directory)):
                path == directory || (path as NSString).deletingLastPathComponent == directory
            case let (.remote(location), .remote(directory)):
                location == directory || (location.backend == directory.backend && location.path.parent == directory.path)
            default:
                false
            }
        }

        @MainActor
        public func dragItem(_ provider: NSItemProvider = NSItemProvider()) -> UIDragItem {
            provider.suggestedName = name
            let item = UIDragItem(itemProvider: provider)
            item.localObject = self
            return item
        }

        @MainActor
        public static func dragged(_ items: [UIDragItem]) -> [FileReference] {
            items.compactMap { $0.localObject as? FileReference }
        }

        public func isFile(of types: [UTType]) -> Bool {
            guard !types.contains(.data) else { return true }
            guard let type = UTType(filenameExtension: (name as NSString).pathExtension) else { return false }
            return types.contains { type.conforms(to: $0) }
        }

        @MainActor
        public static func proposal(for session: UIDropSession, into folder: FileReference?, types: [UTType] = [.data]) -> UIDropOperation {
            let accepted = session.items.contains { item in
                if let file = item.localObject as? FileReference {
                    return (folder.map { !file.isAlreadyIn($0) } ?? true) && file.isFile(of: types)
                }
                return item.itemProvider.fileTypeIdentifier(conformingTo: types) != nil
            }
            return accepted ? .copy : .forbidden
        }
    }

    public extension NSItemProvider {
        func fileTypeIdentifier(conformingTo types: [UTType]) -> String? {
            registeredTypeIdentifiers.first {
                guard let registered = UTType($0), !registered.conforms(to: .url) else { return false }
                return types.contains { registered.conforms(to: $0) }
            }
        }
    }
#endif
