import FilaFormats
import FilaMedia
import FilaProtocol
import UIKit

extension FilePresentation {
    enum Picture {
        case icon(UIImage)
        case thumbnail(UIImage)
    }

    static func canHavePicture(_ node: FileNode) -> Bool {
        node.kind == .regular || node.link?.resolvedKind == .regular
    }

    @MainActor
    static func picture(for path: String, node: FileNode, session: FileSession, large: Bool = false) async -> Picture? {
        guard canHavePicture(node) else { return nil }
        if let executable = await executableImage(for: path, node: node, session: session, large: large) {
            return .icon(executable)
        }
        guard node.kind == .regular else { return nil }
        let side = large ? 512 : 160
        let open: @Sendable () async throws -> Int32 = {
            try await session.perform(retryOnDisconnect: true) {
                try await $0.open(path, flags: O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
            }
        }
        if large || format(of: node) == .image,
           let image = await ThumbnailService.shared.thumbnail(
               path: path, modified: node.modified, byteCount: node.size,
               maxPixelSize: side, square: !large, open: open,
           )
        {
            return Task.isCancelled ? nil : .thumbnail(UIImage(cgImage: image))
        }
        guard case let .device(type) = icon(for: node), !type.isEmpty,
              let page = await ThumbnailService.shared.quickLookThumbnail(
                  path: path, modified: node.modified, byteCount: node.size,
                  maxPixelSize: side, square: !large,
                  workspace: { try await session.makeTemporaryDirectory() },
                  open: open,
              ),
              !Task.isCancelled else { return nil }
        return .thumbnail(UIImage(cgImage: page))
    }

    @MainActor
    private static func executableImage(for path: String, node: FileNode, session: FileSession, large: Bool) async -> UIImage? {
        let isLink = node.kind == .symbolicLink
        let found = await ThumbnailService.shared.isMachO(
            path: path, modified: node.modified,
            byteCount: isLink ? 4 : node.size, cacheResult: !isLink,
        ) {
            try await session.perform(retryOnDisconnect: true) {
                try await $0.open(path, flags: O_RDONLY | O_NONBLOCK | (isLink ? 0 : O_NOFOLLOW))
            }
        }
        guard found, !Task.isCancelled else { return nil }
        return large ? largeImage(for: .artwork("executable")) : image(for: .artwork("executable"))
    }

    static func edged(_ thumbnail: UIImage) -> UIImage {
        let bounds = CGRect(origin: .zero, size: thumbnail.size)
        let format = UIGraphicsImageRendererFormat.preferred().with { $0.scale = thumbnail.scale }
        return UIGraphicsImageRenderer(bounds: bounds, format: format).image { context in
            thumbnail.draw(in: bounds)
            UIColor(white: 0, alpha: 0.15).setStroke()
            context.cgContext.setLineWidth(1 / thumbnail.scale)
            context.stroke(bounds.insetBy(dx: 0.5 / thumbnail.scale, dy: 0.5 / thumbnail.scale))
        }.withRenderingMode(.alwaysOriginal)
    }
}

extension UIImageView {
    func show(_ picture: FilePresentation.Picture) {
        switch picture {
        case let .icon(image):
            showIcon(image)
        case let .thumbnail(image):
            self.image = image
            contentMode = .scaleAspectFill
            clipsToBounds = true
            layer.cornerRadius = 4
            layer.borderWidth = 1 / max(traitCollection.displayScale, 1)
            layer.borderColor = UIColor(white: 0, alpha: 0.15).cgColor
        }
    }

    func showIcon(_ image: UIImage?) {
        self.image = image
        contentMode = .scaleAspectFit
        clipsToBounds = false
        layer.cornerRadius = 0
        layer.borderWidth = 0
    }
}
