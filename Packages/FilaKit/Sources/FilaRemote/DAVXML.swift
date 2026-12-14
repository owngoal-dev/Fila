import FilaProtocol
import Foundation

enum DAVXML {
    static let multistatusOpen = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\r\n<D:multistatus xmlns:D=\"DAV:\">\r\n"
    static let multistatusClose = "</D:multistatus>\r\n"
    static let finiteDepthError = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\r\n<D:error xmlns:D=\"DAV:\"><D:propfind-finite-depth/></D:error>\r\n"

    static func response(href: String, node: FileNode, isCollection: Bool) -> String {
        let resourceType = isCollection ? "<D:collection/>" : ""
        let tag = entityTag(inode: node.inode, size: node.size, modified: node.modified)
        var properties = "<D:displayname>\(escape(node.name))</D:displayname>"
            + "<D:resourcetype>\(resourceType)</D:resourcetype>"
            + "<D:getlastmodified>\(HTTPDate.rfc1123(node.modified))</D:getlastmodified>"
            + "<D:creationdate>\(HTTPDate.iso8601(node.created))</D:creationdate>"
            + "<D:getetag>\(tag)</D:getetag><D:supportedlock/><D:lockdiscovery/>"
        if !isCollection {
            properties += "<D:getcontentlength>\(max(0, node.size))</D:getcontentlength>"
                + "<D:getcontenttype>application/octet-stream</D:getcontenttype>"
        }
        return "<D:response><D:href>\(escape(href))</D:href><D:propstat><D:prop>\(properties)</D:prop>"
            + "<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>\r\n"
    }

    static func entityTag(inode: UInt64, size: Int64, modified: Double) -> String {
        "W/\"\(inode)-\(size)-\(modified.bitPattern)\""
    }

    static func escape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for character in text {
            switch character {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&apos;"
            case "\t", "\n", "\r": out.append(character)
            default:
                if let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1, scalar.value < 0x20 { continue }
                out.append(character)
            }
        }
        return out
    }
}
