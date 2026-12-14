import CryptoKit
import Foundation

enum HTTPAuthentication {
    static let realm = "Fila"
    static let nonceLifetime: TimeInterval = 300

    static func isAuthorized(_ request: HTTPRequest, username: String, password: String, nonces: DigestNonces) -> Bool {
        guard let header = request.header("authorization") else { return false }
        if header.lowercased().hasPrefix("digest ") {
            return verifyDigest(header, method: request.method, target: request.target, username: username, password: password, nonces: nonces)
        }
        return verifyBasic(header, username: username, password: password)
    }

    private static func verifyBasic(_ header: String, username: String, password: String) -> Bool {
        guard header.lowercased().hasPrefix("basic ") else { return false }
        let encoded = String(header.dropFirst("basic ".count)).trimmed
        guard let data = Data(base64Encoded: encoded),
              let text = String(data: data, encoding: .utf8),
              let separator = text.firstIndex(of: ":") else { return false }
        let userMatches = constantTimeEquals(String(text[..<separator]), username)
        let passwordMatches = constantTimeEquals(String(text[text.index(after: separator)...]), password)
        return userMatches && passwordMatches
    }

    private static func verifyDigest(
        _ header: String, method: String, target: String, username: String, password: String, nonces: DigestNonces,
    ) -> Bool {
        let fields = parse(header)
        guard fields["username"] == username,
              let nonce = fields["nonce"], nonces.isValid(nonce),
              let uri = fields["uri"], let response = fields["response"],
              addresses(uri, sameResourceAs: target) else { return false }
        if let algorithm = fields["algorithm"], algorithm.uppercased() != "MD5" { return false }
        if let claimed = fields["realm"], claimed != realm { return false }

        let ha1 = md5("\(username):\(realm):\(password)")
        let ha2 = md5("\(method):\(uri)")
        let expected: String
        if let qop = fields["qop"], let nonceCount = fields["nc"], let clientNonce = fields["cnonce"] {
            guard qop == "auth" else { return false }
            expected = md5("\(ha1):\(nonce):\(nonceCount):\(clientNonce):\(qop):\(ha2)")
        } else {
            expected = md5("\(ha1):\(nonce):\(ha2)")
        }
        return constantTimeEquals(expected, response.lowercased())
    }

    private static func addresses(_ uri: String, sameResourceAs target: String) -> Bool {
        if let claimed = RemotePath.components(of: uri), let asked = RemotePath.components(of: target) {
            return claimed == asked
        }
        return uri == target
    }

    static func challenges(nonces: DigestNonces, for request: HTTPRequest? = nil) -> [String] {
        let stale = request.map { nonceExpired($0, nonces: nonces) } ?? false
        var digest = #"Digest realm="\#(realm)", qop="auth", algorithm=MD5, nonce="\#(nonces.issue())", opaque="\#(realm)""#
        if stale { digest += ", stale=true" }
        return [digest, #"Basic realm="\#(realm)", charset="UTF-8""#]
    }

    private static func nonceExpired(_ request: HTTPRequest, nonces: DigestNonces) -> Bool {
        guard let header = request.header("authorization"), header.lowercased().hasPrefix("digest "),
              let nonce = parse(header)["nonce"] else { return false }
        return !nonces.isValid(nonce)
    }

    static func parse(_ header: String) -> [String: String] {
        var text = Substring(header)
        if text.lowercased().hasPrefix("digest ") { text = text.dropFirst("digest ".count) }
        var fields: [String: String] = [:]
        var name = "", value = "", readingName = true, quoted = false

        func commit() {
            let key = name.trimmed.lowercased()
            if !key.isEmpty { fields[key] = value.trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
            name = ""; value = ""; readingName = true
        }

        for character in text {
            if quoted {
                value.append(character)
                if character == "\"" { quoted = false }
                continue
            }
            switch character {
            case "=" where readingName: readingName = false
            case "\"" where !readingName: quoted = true; value.append(character)
            case ",": commit()
            default: if readingName { name.append(character) } else { value.append(character) }
            }
        }
        commit()
        return fields
    }

    static func md5(_ text: String) -> String {
        Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8), right = Array(rhs.utf8)
        var difference = UInt8(left.count == right.count ? 0 : 1)
        for index in 0 ..< max(left.count, right.count) {
            difference |= (index < left.count ? left[index] : 0) ^ (index < right.count ? right[index] : 0)
        }
        return difference == 0
    }
}

final class DigestNonces: @unchecked Sendable {
    static let limit = 256
    private let lock = NSLock()
    private var issued: [String: Date] = [:]

    func issue() -> String {
        let nonce = Data((0 ..< 16).map { _ in UInt8.random(in: 0 ... 255) }).base64EncodedString()
        lock.lock(); defer { lock.unlock() }
        prune()
        while issued.count >= Self.limit, let oldest = issued.min(by: { $0.value < $1.value })?.key {
            issued[oldest] = nil
        }
        issued[nonce] = Date()
        return nonce
    }

    func isValid(_ nonce: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        prune()
        return issued[nonce] != nil
    }

    func removeAll() { lock.lock(); defer { lock.unlock() }; issued.removeAll() }

    private func prune() {
        let cutoff = Date().addingTimeInterval(-HTTPAuthentication.nonceLifetime)
        issued = issued.filter { $0.value > cutoff }
    }
}
