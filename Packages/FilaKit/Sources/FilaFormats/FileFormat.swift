import Foundation
import UniformTypeIdentifiers

public enum FileFormat: Sendable, Hashable, CaseIterable {
    case propertyList, machO, archive, image, audio, video, pdf, document, sqlite, text, binary

    public static let detectionByteCount = 512

    public static func detect(head: Data, name: String) -> FileFormat {
        let head = Data(head.prefix(detectionByteCount))
        if let document = documentTypes[extensionOf(name)] {
            if head.isEmpty || head.starts(with: document.container.signature) { return .document }
            return signatureMatch(head) ?? (hasBinaryControls(head) ? .binary : .text)
        }
        return signatureMatch(head) ?? extensionMatch(name) ?? (hasBinaryControls(head) ? .binary : .text)
    }

    public static func documentMIMEType(name: String) -> String? { documentTypes[extensionOf(name)]?.mimeType }
    public static func detect(name: String) -> FileFormat? { extensionMatch(name) }

    public static func isCoreAudio(head: Data, name: String) -> Bool {
        extensionOf(name) == "caf" || head.starts(with: cafHeaderSignature)
    }
}

private let cafHeaderSignature: [UInt8] = [0x63, 0x61, 0x66, 0x66, 0x00, 0x01, 0x00, 0x00] // caff v1

private let prefixSignatures: [([UInt8], FileFormat)] = [
    (cafHeaderSignature, .audio), // CAF container
    ([0x62, 0x70, 0x6C, 0x69, 0x73, 0x74], .propertyList), // bplist
    ([0x53, 0x51, 0x4C, 0x69, 0x74, 0x65, 0x20, 0x66], .sqlite), // SQLite f
    ([0x25, 0x50, 0x44, 0x46], .pdf), // %PDF
    ([0x50, 0x4B, 0x03, 0x04], .archive), ([0x50, 0x4B, 0x05, 0x06], .archive), // zip
    ([0x1F, 0x8B], .archive), // gzip
    ([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00], .archive), // xz
    ([0x42, 0x5A, 0x68], .archive), // bzip2
    ([0x21, 0x3C, 0x61, 0x72, 0x63, 0x68, 0x3E], .archive), // !<arch> (.deb)
    ([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C], .archive), // 7z
    ([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07], .archive), // Rar!
    ([0x28, 0xB5, 0x2F, 0xFD], .archive), // zstd
    ([0x04, 0x22, 0x4D, 0x18], .archive), // lz4
    ([0x78, 0x61, 0x72, 0x21], .archive), // xar!
    ([0xFF, 0xD8, 0xFF], .image), ([0x89, 0x50, 0x4E, 0x47], .image), ([0x47, 0x49, 0x46, 0x38], .image),
    ([0xCF, 0xFA, 0xED, 0xFE], .machO), ([0xCE, 0xFA, 0xED, 0xFE], .machO),
    ([0xFE, 0xED, 0xFA, 0xCF], .machO), ([0xFE, 0xED, 0xFA, 0xCE], .machO),
    ([0xCA, 0xFE, 0xBA, 0xBE], .machO), ([0xBE, 0xBA, 0xFE, 0xCA], .machO),
    ([0xCA, 0xFE, 0xBA, 0xBF], .machO), ([0xBF, 0xBA, 0xFE, 0xCA], .machO),
]

private func signatureMatch(_ head: Data) -> FileFormat? {
    for (magic, format) in prefixSignatures where head.starts(with: magic) { return format }
    if isXMLPropertyList(head) { return .propertyList }
    if head.count >= 262, head[257 ..< 262].elementsEqual([0x75, 0x73, 0x74, 0x61, 0x72]) { return .archive } // ustar
    return nil
}

private struct DocumentType {
    enum Container {
        case zip, compoundFile, rtf
        var signature: [UInt8] {
            switch self {
            case .zip: [0x50, 0x4B, 0x03, 0x04]
            case .compoundFile: [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
            case .rtf: Array("{\\rtf".utf8)
            }
        }
    }

    let mimeType: String
    let container: Container
}

private let documentTypes: [String: DocumentType] = [
    "doc": .init(mimeType: "application/msword", container: .compoundFile),
    "dot": .init(mimeType: "application/msword", container: .compoundFile),
    "docx": .init(mimeType: "application/vnd.openxmlformats-officedocument.wordprocessingml.document", container: .zip),
    "dotx": .init(mimeType: "application/vnd.openxmlformats-officedocument.wordprocessingml.template", container: .zip),
    "docm": .init(mimeType: "application/vnd.ms-word.document.macroenabled.12", container: .zip),
    "xls": .init(mimeType: "application/vnd.ms-excel", container: .compoundFile),
    "xlt": .init(mimeType: "application/vnd.ms-excel", container: .compoundFile),
    "xla": .init(mimeType: "application/vnd.ms-excel", container: .compoundFile),
    "xlsx": .init(mimeType: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", container: .zip),
    "xltx": .init(mimeType: "application/vnd.openxmlformats-officedocument.spreadsheetml.template", container: .zip),
    "xlsm": .init(mimeType: "application/vnd.ms-excel.sheet.macroenabled.12", container: .zip),
    "xltm": .init(mimeType: "application/vnd.ms-excel.template.macroenabled.12", container: .zip),
    "ppt": .init(mimeType: "application/vnd.ms-powerpoint", container: .compoundFile),
    "pps": .init(mimeType: "application/vnd.ms-powerpoint", container: .compoundFile),
    "pot": .init(mimeType: "application/vnd.ms-powerpoint", container: .compoundFile),
    "pptx": .init(mimeType: "application/vnd.openxmlformats-officedocument.presentationml.presentation", container: .zip),
    "ppsx": .init(mimeType: "application/vnd.openxmlformats-officedocument.presentationml.slideshow", container: .zip),
    "potx": .init(mimeType: "application/vnd.openxmlformats-officedocument.presentationml.template", container: .zip),
    "pptm": .init(mimeType: "application/vnd.ms-powerpoint.presentation.macroenabled.12", container: .zip),
    "ppsm": .init(mimeType: "application/vnd.ms-powerpoint.slideshow.macroenabled.12", container: .zip),
    "potm": .init(mimeType: "application/vnd.ms-powerpoint.template.macroenabled.12", container: .zip),
    "pages": .init(mimeType: "application/vnd.iwork.pages.archive", container: .zip),
    "numbers": .init(mimeType: "application/vnd.iwork.numbers.archive", container: .zip),
    "key": .init(mimeType: "application/vnd.iwork.keynote.archive", container: .zip),
    "rtf": .init(mimeType: "application/rtf", container: .rtf),
]

private func extensionOf(_ name: String) -> String { (name as NSString).pathExtension.lowercased() }

private func extensionMatch(_ name: String) -> FileFormat? {
    let ext = extensionOf(name)
    if documentTypes[ext] != nil { return .document }
    switch ext {
    case "plist", "strings", "entitlements": return .propertyList
    case "zip", "ipa", "deb", "tar", "gz", "tgz", "xz", "txz", "bz2", "tbz", "7z",
         "rar", "zst", "lz4", "lzma", "xar", "cpio", "iso", "cab", "lha", "lzh", "a": return .archive
    case "png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "tiff", "bmp", "icns": return .image
    case "mp3", "m4a", "aac", "wav", "aiff", "caf", "flac": return .audio
    case "mp4", "mov", "m4v", "mkv", "avi": return .video
    case "pdf": return .pdf
    case "db", "sqlite", "sqlite3": return .sqlite
    case "bin": return .binary
    case "txt", "md", "json", "log", "sh", "conf", "cfg", "ini", "yml", "yaml", "c", "h", "m",
         "mm", "swift", "js", "py", "rb", "html", "css", "xml", "caml", "pl", "list": return .text
    default: break
    }
    guard !ext.isEmpty, let type = UTType(filenameExtension: ext), !type.isDynamic else { return nil }
    if type.conforms(to: .image) { return .image }
    if type.conforms(to: .audio) { return .audio }
    if type.conforms(to: .movie) { return .video }
    if type.conforms(to: .archive) { return .archive }
    if type.conforms(to: .text) { return .text }
    guard let mime = type.preferredMIMEType, mime != "application/octet-stream" else { return nil }
    if mime.hasPrefix("text/") || mime.hasSuffix("+xml") || mime.hasSuffix("+json")
        || mime == "application/xml" || mime == "application/json"
    { return .text }
    return .binary
}

private func hasBinaryControls(_ head: Data) -> Bool {
    head.contains { byte in
        switch byte {
        case 0x07 ... 0x0D, 0x1A, 0x1B: false
        case 0x00 ... 0x1F, 0x7F: true
        default: false
        }
    }
}

private func isXMLPropertyList(_ head: Data) -> Bool {
    guard !head.isEmpty else { return false }
    let root = PropertyListRoot()
    let parser = XMLParser(data: head)
    parser.delegate = root
    parser.shouldResolveExternalEntities = false
    parser.externalEntityResolvingPolicy = .never
    parser.parse()
    return root.isPropertyList
}

private final class PropertyListRoot: NSObject, XMLParserDelegate {
    var isPropertyList = false
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI _: String?, qualifiedName _: String?, attributes _: [String: String]) {
        isPropertyList = elementName == "plist"
        parser.abortParsing()
    }
}
