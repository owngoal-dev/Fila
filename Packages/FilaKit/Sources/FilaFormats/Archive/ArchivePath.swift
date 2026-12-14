import FilaProtocol
import Foundation

public enum ArchivePath {
    private static let slash = UInt8(ascii: "/")
    static let maximumDisplayByteCount = Int(MAXPATHLEN)

    public static func isFinderMetadata(_ path: String) -> Bool {
        let names = components(of: path)
        return names.last == ".DS_Store" || names.contains("__MACOSX")
    }

    // Split on raw UTF-8 '/' so '/' + combining mark cannot smuggle a '..' component.
    public static func components(of path: String) -> [String] {
        path.utf8.split(separator: slash, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
    }

    public static func isComponent(_ name: String) -> Bool { FilaGuard.isComponent(name) }

    public static func extractionFolderName(for name: String) -> String {
        let file = (name as NSString).lastPathComponent
        let suffixes = [".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst", ".tar.zstd", ".tar.lzma", ".tar.lz4", ".tar.lz", ".tar.Z"]
        if let suffix = suffixes.first(where: { file.lowercased().hasSuffix($0.lowercased()) }) {
            return String(file.dropLast(suffix.count))
        }
        return (file as NSString).deletingPathExtension
    }

    static func displayName(_ name: String) -> String {
        var shown = String.UnicodeScalarView()
        var byteCount = 0
        for scalar in name.unicodeScalars {
            let visible: Unicode.Scalar = switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: "\u{FFFD}"
            default: scalar
            }
            byteCount += UTF8.width(visible)
            guard byteCount <= maximumDisplayByteCount else { shown.append("…"); break }
            shown.append(visible)
        }
        return String(shown)
    }

    public static func validated(_ declared: String) -> String? {
        guard let first = declared.utf8.first, first != slash, !declared.utf8.contains(0) else { return nil }
        var kept: [String] = []
        for component in components(of: declared) {
            if component.utf8.elementsEqual(".".utf8) { continue }
            guard isComponent(component) else { return nil }
            kept.append(component)
        }
        return kept.isEmpty ? nil : kept.joined(separator: "/")
    }
}
