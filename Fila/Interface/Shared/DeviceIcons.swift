import FilaMedia
import Foundation
import UIKit

@MainActor
enum DeviceIcons {
    static let side = 192
    static let largeSide = 576
    private static var cache: [String: UIImage] = [:]
    private static let commonTypes = ["", "docx", "xlsx", "pptx", "pages", "numbers", "key", "epub"]

    static func image(for type: String) -> UIImage {
        if let hit = cache[type] { return hit }
        let url = URL(fileURLWithPath: type.isEmpty ? "/probe" : "/probe.\(type)")
        let largest = UIDocumentInteractionController(url: url).icons.max { $0.size.width * $0.scale < $1.size.width * $1.scale }
        let image = (largest ?? UIImage()).withRenderingMode(.alwaysOriginal)
        cache[type] = image
        return image
    }

    static func largeImage(for type: String) async -> UIImage {
        await quickLookImage(for: type, side: largeSide) ?? image(for: type)
    }

    static func prewarm() {
        Task(priority: .utility) {
            for type in commonTypes {
                if let image = await quickLookImage(for: type, side: side) { cache[type] = image }
            }
        }
    }

    private static func quickLookImage(for type: String, side: Int) async -> UIImage? {
        guard let probe = probePath(for: type),
              let icon = await ThumbnailService.shared.quickLookIcon(path: probe, maxPixelSize: side) else { return nil }
        return UIImage(cgImage: icon, scale: 3, orientation: .up).withRenderingMode(.alwaysOriginal)
    }

    private static func probePath(for type: String) -> String? {
        guard let probes else { return nil }
        let path = probes.appendingPathComponent(type.isEmpty ? "file" : "file.\(type)").path
        let descriptor = open(path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return nil }
        close(descriptor)
        return path
    }

    private static let probes: URL? = {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let directory = caches.appendingPathComponent("wiki.qaq.fila/DeviceIconProbes", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return directory
        } catch { return nil }
    }()
}
