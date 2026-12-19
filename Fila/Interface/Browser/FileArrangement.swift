import FilaBackendKit
import FilaProtocol
import Foundation

struct FileArrangement: Sendable {
    var showsHidden: Bool
    var sortKey: FileSortKey
    var ascending: Bool
    var foldersFirst: Bool = true
    var excluded: Set<String> = []
    var revealed: Set<String> = []

    func arrange(_ nodes: [FileNode]) -> [FileNode] {
        var seen = excluded
        var items = nodes.filter { seen.insert($0.name).inserted }
        if !showsHidden {
            items.removeAll { $0.isHidden && !revealed.contains($0.name) }
        }
        return items.sorted(by: precedes)
    }

    private func precedes(_ lhs: FileNode, _ rhs: FileNode) -> Bool {
        if foldersFirst, lhs.isNavigable != rhs.isNavigable { return lhs.isNavigable }
        let order: ComparisonResult = switch sortKey {
        case .name: lhs.name.localizedStandardCompare(rhs.name)
        case .date: compare(lhs.modified, rhs.modified)
        case .size: compare(lhs.size, rhs.size)
        case .kind: FilePresentation.sortKind(for: lhs).compare(FilePresentation.sortKind(for: rhs))
        }
        guard order != .orderedSame else {
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        return ascending ? order == .orderedAscending : order == .orderedDescending
    }

    private func compare<T: Comparable>(_ lhs: T, _ rhs: T) -> ComparisonResult {
        lhs == rhs ? .orderedSame : (lhs < rhs ? .orderedAscending : .orderedDescending)
    }
}
