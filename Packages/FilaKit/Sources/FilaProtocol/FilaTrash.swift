import Foundation

public enum FilaTrash {
    public static let directoryName = ".fila-trash"
    public static let originAttribute = "wiki.qaq.fila.origin"
    public static let jobAttribute = "wiki.qaq.fila.trash-job"

    public static func directory(under base: String) -> String {
        base == "/" ? "/" + directoryName : base + "/" + directoryName
    }

    /// Updating a sideloaded app can move its data container. Maps an origin recorded under a former
    /// container to the same place under `container`, and returns any other origin unchanged.
    public static func origin(_ recorded: String, movedInto container: String) -> String {
        let siblings = (container as NSString).deletingLastPathComponent + "/"
        guard recorded.hasPrefix(siblings) else { return recorded }
        let parts = recorded.dropFirst(siblings.count).split(separator: "/", maxSplits: 1)
        guard parts.count == 2, UUID(uuidString: String(parts[0])) != nil else { return recorded }
        return container + "/" + parts[1]
    }

    /// Appends `-<suffix>`, truncating the stem on a Unicode scalar boundary to fit within `NAME_MAX` (255 bytes).
    public static func itemName(_ name: String, suffix: Int) -> String {
        guard suffix > 0 else { return name }
        let tail = "-\(suffix)"
        let budget = 255 - tail.utf8.count
        var stem = String.UnicodeScalarView()
        var length = 0
        for scalar in name.unicodeScalars {
            length += UTF8.width(scalar)
            guard length <= budget else { break }
            stem.append(scalar)
        }
        return String(stem) + tail
    }
}
