import Foundation

struct TextEncoding: Equatable {
    var encoding: String.Encoding
    var byteOrderMark = Data()

    struct Decoded {
        var text: String
        var encoding: TextEncoding
        var isEditable: Bool
    }

    func encode(_ text: String) -> Data? {
        text.data(using: encoding).map { byteOrderMark + $0 }
    }

    // UTF-32 before UTF-16 because FF FE 00 00 starts both.
    private static let marks: [(bytes: [UInt8], encoding: String.Encoding)] = [
        ([0xFF, 0xFE, 0x00, 0x00], .utf32LittleEndian),
        ([0x00, 0x00, 0xFE, 0xFF], .utf32BigEndian),
        ([0xEF, 0xBB, 0xBF], .utf8),
        ([0xFF, 0xFE], .utf16LittleEndian),
        ([0xFE, 0xFF], .utf16BigEndian),
    ]

    static func decode(_ data: Data, allowingTruncation: Bool) -> Decoded {
        for mark in marks where data.starts(with: mark.bytes) {
            let candidate = TextEncoding(encoding: mark.encoding, byteOrderMark: Data(mark.bytes))
            if let decoded = candidate.decode(Data(data.dropFirst(mark.bytes.count)), allowingTruncation: allowingTruncation) {
                return decoded
            }
        }
        if let encoding = utf16WithoutMark(data),
           let decoded = TextEncoding(encoding: encoding).decode(data, allowingTruncation: allowingTruncation)
        {
            return decoded
        }
        if let decoded = TextEncoding(encoding: .utf8).decode(data, allowingTruncation: allowingTruncation) {
            return decoded
        }
        let text = String(data: data, encoding: .isoLatin1) ?? ""
        return Decoded(text: text, encoding: TextEncoding(encoding: .isoLatin1), isEditable: !data.contains(0))
    }

    private func decode(_ body: Data, allowingTruncation: Bool) -> Decoded? {
        if encoding == .utf8 {
            let isEditable = !byteOrderMark.isEmpty || !body.contains(0)
            if let text = String(data: body, encoding: .utf8) {
                return Decoded(text: text, encoding: self, isEditable: isEditable && Data(text.utf8) == body)
            }
            guard allowingTruncation else { return nil }
            for trim in 1 ... 3 where body.count > trim {
                let kept = body.dropLast(trim)
                if let text = String(data: kept, encoding: .utf8) {
                    return Decoded(text: text, encoding: self, isEditable: isEditable && Data(text.utf8) == kept)
                }
            }
            return nil
        }
        let unit = encoding == .utf32LittleEndian || encoding == .utf32BigEndian ? 4 : 2
        let body = allowingTruncation ? body.prefix(body.count - body.count % unit) : body
        guard body.count % unit == 0, let text = String(data: body, encoding: encoding) else { return nil }
        return Decoded(text: text, encoding: self, isEditable: text.data(using: encoding) == body)
    }

    private static func utf16WithoutMark(_ data: Data) -> String.Encoding? {
        let sample = data.prefix(4096)
        let pairs = sample.count / 2
        guard pairs >= 2 else { return nil }
        var (zerosFirst, zerosSecond) = (0, 0)
        for (offset, byte) in sample.prefix(pairs * 2).enumerated() where byte == 0 {
            if offset.isMultiple(of: 2) { zerosFirst += 1 } else { zerosSecond += 1 }
        }
        let needed = pairs < 8 ? pairs : (pairs * 2 + 4) / 5
        if zerosSecond >= needed, zerosFirst * 10 < pairs { return .utf16LittleEndian }
        if zerosFirst >= needed, zerosSecond * 10 < pairs { return .utf16BigEndian }
        return nil
    }
}
