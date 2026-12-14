import FilaFormats
import FilaProtocol
import Foundation
import UIKit
import UniformTypeIdentifiers

enum FilePresentation {
    enum Icon: Hashable {
        case artwork(String)
        case device(String)
    }

    static let largeSide: CGFloat = 192
    @MainActor private static var artworkCache: [String: UIImage] = [:]

    static func format(of node: FileNode) -> FileFormat {
        FileFormat.detect(head: Data(), name: node.name)
    }

    static func icon(for node: FileNode) -> Icon {
        guard node.kind == .symbolicLink else { return icon(kind: node.kind, name: node.name) }
        guard let link = node.link, let kind = link.resolvedKind else { return .artwork("broken-link") }
        return icon(kind: kind, name: (link.target as NSString).lastPathComponent)
    }

    private static func icon(kind: FileKind, name: String) -> Icon {
        let ext = (name as NSString).pathExtension.lowercased()
        switch kind {
        case .directory:
            switch ext {
            case "app": return .artwork("application")
            case "kext", "framework": return .artwork("kext")
            default: return .artwork("folder")
            }
        case .symbolicLink: return .artwork("broken-link")
        case .fifo, .socket, .blockDevice, .characterDevice: return .artwork("special")
        case .regular, .unknown: break
        }
        switch ext {
        case "ttf", "ttc", "otf", "dfont": return .artwork("font")
        case "ips", "crash", "panic", "hang", "spin", "diag": return .artwork("report")
        default: break
        }
        switch FileFormat.detect(name: name) {
        case .propertyList: return .artwork("plist")
        case .machO: return .artwork("executable")
        case .archive: return .artwork("archive")
        case .image: return .artwork("image")
        case .audio: return .artwork("audio")
        case .video: return .artwork("video")
        case .pdf: return .artwork("pdf")
        case .text: return .artwork("text")
        case .document, .sqlite, .binary, nil:
            let declared = UTType(filenameExtension: ext).map { !$0.isDynamic } ?? false
            return declared ? .device(ext) : .artwork("document")
        }
    }

    @MainActor
    static func image(for node: FileNode) -> UIImage? { image(for: icon(for: node)) }

    @MainActor
    static func image(kind: FileKind, name: String) -> UIImage? { image(for: icon(kind: kind, name: name)) }

    @MainActor
    static func image(for icon: Icon) -> UIImage? {
        switch icon {
        case let .device(type): return DeviceIcons.image(for: type)
        case let .artwork(name):
            if let hit = artworkCache[name] { return hit }
            let image = UIImage(named: "FileIcons/\(name)")?.withRenderingMode(.alwaysOriginal)
            artworkCache[name] = image
            return image
        }
    }

    @MainActor
    static func largeImage(for icon: Icon) -> UIImage? {
        switch icon {
        case let .device(type): DeviceIcons.image(for: type)
        case let .artwork(name): UIImage(named: "FileIcons/\(name)-large")?.withRenderingMode(.alwaysOriginal)
        }
    }

    static func sortKind(for node: FileNode) -> String {
        (node.name as NSString).pathExtension.lowercased()
    }

    /// Maps control characters and line breaks 1-to-1 in UTF-16 to Unicode control pictures for display.
    static func visibleName(_ name: String) -> String {
        guard name.unicodeScalars.contains(where: isControl) else { return name }
        var visible = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            let mapped: UInt32? = switch scalar.value {
            case 0 ..< 0x20: 0x2400 + scalar.value
            case 0x7F: 0x2421
            case 0x85, 0x2028, 0x2029: 0x2424
            default: nil
            }
            visible.append(mapped.flatMap(Unicode.Scalar.init) ?? scalar)
        }
        return String(visible)
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0 ..< 0x20, 0x7F, 0x85, 0x2028, 0x2029: true
        default: false
        }
    }

    static func sizeLabel(for node: FileNode) -> String {
        switch node.kind {
        case .directory, .symbolicLink: ""
        default: byteLabel(node.size)
        }
    }

    static func byteLabel(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    static func dateLabel(_ epochSeconds: Double) -> String {
        guard epochSeconds > 0 else { return "" }
        return dateFormatter.string(from: Date(timeIntervalSince1970: epochSeconds))
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
}
