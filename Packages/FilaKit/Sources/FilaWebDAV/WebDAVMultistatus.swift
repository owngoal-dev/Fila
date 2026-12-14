import Foundation

struct WebDAVResource: Equatable, Sendable {
    var href: String
    var isCollection = false
    var contentLength: Int64?
    var lastModified: Date?
    var etag: String?

    var components: [String]? {
        let raw: String
        if let url = URL(string: href), url.scheme != nil {
            guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
            raw = parts.percentEncodedPath
        } else {
            raw = href
        }
        return Self.components(ofEncodedPath: raw)
    }

    static func components(ofEncodedPath path: String) -> [String]? {
        var decoded: [String] = []
        for piece in path.split(separator: "/", omittingEmptySubsequences: true) {
            guard let component = String(piece).removingPercentEncoding else { return nil }
            decoded.append(component)
        }
        return decoded
    }
}

enum WebDAVMultistatus {
    static let namespace = "DAV:"
    static let propfindBody = Data(
        "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:propfind xmlns:D=\"DAV:\"><D:prop><D:resourcetype/><D:getcontentlength/><D:getlastmodified/><D:getetag/></D:prop></D:propfind>".utf8
    )

    static func parse(_ data: Data) throws -> [WebDAVResource] {
        let parser = XMLParser(data: data)
        let reader = Reader()
        parser.delegate = reader
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), reader.sawMultistatus else { throw WebDAVError.invalidResponse }
        return reader.resources
    }

    static func date(_ text: String) -> Date? {
        guard let date = rfc1123.date(from: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              date.timeIntervalSince1970 > 0 else { return nil }
        return date
    }

    private static let rfc1123: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()

    private final class Reader: NSObject, XMLParserDelegate {
        var resources: [WebDAVResource] = []
        var sawMultistatus = false
        private var current: WebDAVResource?
        private var pending: WebDAVResource?
        private var propstatStatus: Int?
        private var text = ""
        private var stack: [String] = []

        func parser(_: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName _: String?, attributes _: [String: String] = [:]) {
            text = ""
            guard namespaceURI == WebDAVMultistatus.namespace else { stack.append(""); return }
            stack.append(element)
            switch element {
            case "multistatus": sawMultistatus = true
            case "response": current = WebDAVResource(href: "")
            case "propstat": pending = current; propstatStatus = nil
            case "collection" where stack.dropLast().last == "resourcetype": pending?.isCollection = true
            default: break
            }
        }

        func parser(_: XMLParser, foundCharacters string: String) { text += string }

        func parser(_: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName _: String?) {
            defer { stack.removeLast(); text = "" }
            guard namespaceURI == WebDAVMultistatus.namespace else { return }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch element {
            case "href" where stack.dropLast().last == "response": current?.href = value
            case "status" where stack.dropLast().last == "propstat":
                let parts = value.split(separator: " ")
                propstatStatus = parts.count >= 2 ? Int(parts[1]) : nil
            case "getcontentlength": pending?.contentLength = Int64(value)
            case "getlastmodified": pending?.lastModified = WebDAVMultistatus.date(value)
            case "getetag": pending?.etag = value.isEmpty ? nil : value
            case "propstat":
                if let pending, let status = propstatStatus, (200 ..< 300).contains(status) { current = pending }
                pending = nil
            case "response":
                if let current, !current.href.isEmpty { resources.append(current) }
                current = nil
            default: break
            }
        }
    }
}
