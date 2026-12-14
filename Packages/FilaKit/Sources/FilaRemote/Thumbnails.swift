import FilaProtocol
import Foundation
import UniformTypeIdentifiers
#if canImport(QuickLookThumbnailing)
    import ImageIO
    import QuickLookThumbnailing
#endif

extension WebDAVHandler {
    static func thumbnailSide(in target: String) -> Int? {
        guard let mark = target.firstIndex(of: "?") else { return nil }
        for pair in target[target.index(after: mark)...].split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard parts.first == "thumbnail" else { continue }
            return min(max(Int(parts.count > 1 ? parts[1] : "") ?? 64, 16), 512)
        }
        return nil
    }

    func thumbnail(path: String, side: Int, node: FileNode, on http: HTTPConnection, includeBody: Bool) async throws -> Int {
        guard let png = await Thumbnailer.png(for: path, side: side) else { return try await sendStatus(http, 404) }
        try await http.write(head(200, headers: [
            ("Content-Type", "image/png"),
            ("Cache-Control", "private, max-age=3600"),
            ("ETag", "\"t\(node.inode)-\(side)-\(Int64(node.modified))\""),
        ], contentLength: png.count))
        if includeBody { try await http.write(png) }
        return 200
    }

    static func typeIconRequest(_ asset: String) -> (name: String, isDirectory: Bool)? {
        guard asset.hasPrefix("icon-"), asset.hasSuffix(".png") else { return nil }
        let parts = asset.dropFirst("icon-".count).dropLast(".png".count)
            .split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard let kind = parts.first, kind == "dir" || kind == "file" else { return nil }
        let type = parts.count > 1 ? String(parts[1]) : ""
        guard parts.count == 1 || !type.isEmpty, type.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return (type.isEmpty ? "x" : "x.\(type)", kind == "dir")
    }

    func typeIcon(for item: (name: String, isDirectory: Bool), on http: HTTPConnection, includeBody: Bool) async throws -> Int {
        guard let png = await configuration.typeIcon?(item.name, item.isDirectory) else { return try await sendStatus(http, 404) }
        try await http.write(head(200, headers: [("Content-Type", "image/png"), ("Cache-Control", "private, max-age=86400")], contentLength: png.count))
        if includeBody { try await http.write(png) }
        return 200
    }
}

enum Thumbnailer {
    static func png(for path: String, side: Int) async -> Data? {
        #if canImport(QuickLookThumbnailing)
            guard access(path, R_OK) == 0 else { return nil }
            let request = QLThumbnailGenerator.Request(
                fileAt: URL(fileURLWithPath: path), size: CGSize(width: side, height: side), scale: 1, representationTypes: .thumbnail,
            )
            guard let representation = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) else { return nil }
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, representation.cgImage, nil)
            return CGImageDestinationFinalize(destination) ? data as Data : nil
        #else
            return nil
        #endif
    }
}
