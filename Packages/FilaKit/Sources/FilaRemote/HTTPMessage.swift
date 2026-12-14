import Foundation
import NIOHTTP1

struct HTTPRequest {
    var method: String
    var target: String
    var headers: [String: String]

    func header(_ name: String) -> String? { headers[name.lowercased()] }

    var contentLength: Int? {
        header("content-length").flatMap { Int($0.trimmed) }.flatMap { $0 >= 0 ? $0 : nil }
    }

    var isChunked: Bool { header("transfer-encoding")?.lowercased().contains("chunked") == true }
    var expectsContinue: Bool { header("expect")?.lowercased().contains("100-continue") == true }
    var depth: String { header("depth")?.trimmed.lowercased() ?? "infinity" }
    var allowsOverwrite: Bool { header("overwrite")?.trimmed.uppercased() != "F" }
    var wantsKeepAlive: Bool { header("connection")?.lowercased().contains("close") != true }

    init(method: String, target: String, headers: [String: String]) {
        self.method = method
        self.target = target
        self.headers = headers
    }

    init(_ head: NIOHTTP1.HTTPRequestHead) {
        method = head.method.rawValue
        target = head.uri
        headers = [:]
        for (name, value) in head.headers {
            let key = name.lowercased()
            headers[key] = headers[key].map { $0 + ", " + value } ?? value
        }
        if !head.isKeepAlive { headers["connection"] = "close" }
    }
}

struct ByteRange {
    var offset: Int64
    var count: Int64

    enum Parsed { case absent, range(ByteRange), unsatisfiable }

    static func parse(_ header: String?, fileSize: Int64) -> Parsed {
        guard let header, header.lowercased().hasPrefix("bytes=") else { return .absent }
        let spec = header.dropFirst("bytes=".count).trimmed
        guard !spec.contains(",") else { return .absent }
        let parts = spec.components(separatedBy: "-")
        guard parts.count == 2 else { return .absent }
        let first = parts[0].trimmed, last = parts[1].trimmed
        if first.isEmpty {
            guard let suffix = Int64(last), suffix > 0 else { return .absent }
            let count = min(suffix, fileSize)
            return count == 0 ? .unsatisfiable : .range(ByteRange(offset: fileSize - count, count: count))
        }
        guard let start = Int64(first), start >= 0 else { return .absent }
        guard start < fileSize else { return .unsatisfiable }
        let end = last.isEmpty ? fileSize - 1 : (Int64(last) ?? fileSize - 1)
        guard end >= start else { return .unsatisfiable }
        return .range(ByteRange(offset: start, count: min(end, fileSize - 1) - start + 1))
    }
}

enum HTTPDate {
    private static func makeFormatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = format
        return formatter
    }

    private static let http = makeFormatter("EEE, dd MMM yyyy HH:mm:ss 'GMT'")
    private static let iso = makeFormatter("yyyy-MM-dd'T'HH:mm:ss'Z'")

    static func rfc1123(_ seconds: Double) -> String { http.string(from: Date(timeIntervalSince1970: seconds)) }
    static func iso8601(_ seconds: Double) -> String { iso.string(from: Date(timeIntervalSince1970: seconds)) }
}

extension StringProtocol {
    var trimmed: String { trimmingCharacters(in: .whitespaces) }
}
