import Foundation

public extension FilaLog {
    static let redactedPlaceholder = "<redacted>"

    private static let announcesASecret: Set<String> = [
        "-p", "--password", "--passwd", "--pass",
        "--token", "--secret", "--apikey", "--api-key",
        "basic", "bearer", "digest",
    ]

    private static let secretHeaders = [
        "authorization:", "proxy-authorization:", "www-authenticate:",
        "cookie:", "set-cookie:",
    ]

    private static let secretKeys = [
        "password", "passwd", "pass", "pw",
        "token", "secret", "apikey", "api_key", "key",
        "auth", "credential", "credentials",
    ]

    static func redacting(_ message: String) -> String {
        var tokens = message.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        var redactNextToken = false
        var index = 0
        while index < tokens.count {
            defer { index += 1 }
            let token = tokens[index]
            if token.isEmpty { continue }

            if redactNextToken {
                redactNextToken = false
                tokens[index] = redactedPlaceholder
                continue
            }

            let lowered = token.lowercased()
            if let header = secretHeaders.first(where: { lowered.hasPrefix($0) }) {
                if lowered.count > header.count {
                    tokens[index] = String(token.prefix(header.count)) + redactedPlaceholder
                    tokens.removeSubrange((index + 1)...)
                } else {
                    tokens.replaceSubrange((index + 1)..., with: [redactedPlaceholder])
                }
                break
            }
            if announcesASecret.contains(lowered) {
                redactNextToken = true
            } else if let redacted = redactingUserInfo(token) {
                tokens[index] = redacted
            } else if let assignment = redactingAssignment(token) {
                tokens[index] = assignment.redacted
                redactNextToken = assignment.valueFollows
            }
        }
        return tokens.joined(separator: " ")
    }

    private static func redactingUserInfo(_ token: String) -> String? {
        guard let at = token.lastIndex(of: "@") else { return nil }
        let head = token[..<at]
        let start = head.range(of: "//")?.upperBound ?? head.startIndex
        guard let colon = head[start...].firstIndex(of: ":") else { return nil }
        return token[...colon] + redactedPlaceholder + token[at...]
    }

    private static func redactingAssignment(_ token: String) -> (redacted: String, valueFollows: Bool)? {
        var start = token.startIndex
        while start < token.endIndex {
            let end = token[start...].firstIndex(where: { $0 == "?" || $0 == "&" }) ?? token.endIndex
            if let separator = token[start ..< end].firstIndex(where: { $0 == "=" || $0 == ":" }) {
                let key = token[start ..< separator].lowercased()
                if !key.isEmpty, secretKeys.contains(where: { key.hasSuffix($0) }) {
                    let valueStart = token.index(after: separator)
                    guard valueStart < token.endIndex else { return (token, true) }
                    return (token[...separator] + redactedPlaceholder, false)
                }
            }
            guard end < token.endIndex else { break }
            start = token.index(after: end)
        }
        return nil
    }
}
