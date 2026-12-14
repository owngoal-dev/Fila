import Foundation

indirect enum PropertyListValue {
    case dictionary([(key: String, value: PropertyListValue)])
    case array([PropertyListValue])
    case string(String)
    case integer(Int64)
    case real(Double)
    case boolean(Bool)
    case date(Date)
    case data(Data)
    case readOnly(String)

    var supportsEditing: Bool {
        switch self {
        case let .dictionary(pairs): pairs.allSatisfy(\.value.supportsEditing)
        case let .array(items): items.allSatisfy(\.supportsEditing)
        case .readOnly: false
        default: true
        }
    }

    var isContainer: Bool {
        switch self {
        case .dictionary, .array: true
        default: false
        }
    }

    var childCount: Int {
        switch self {
        case let .dictionary(pairs): pairs.count
        case let .array(items): items.count
        default: 0
        }
    }

    var summary: String {
        switch self {
        case let .dictionary(pairs): String(format: String(localized: "%lld items"), Int64(pairs.count))
        case let .array(items): String(format: String(localized: "%lld items"), Int64(items.count))
        case let .string(text): text
        case let .integer(number): String(number)
        case let .real(number): String(number)
        case let .boolean(flag): flag ? "true" : "false"
        case let .date(date): ISO8601DateFormatter().string(from: date)
        case let .data(bytes): ByteCountFormatter.string(fromByteCount: Int64(bytes.count), countStyle: .binary)
        case let .readOnly(summary): summary
        }
    }

    var typeName: String {
        switch self {
        case .dictionary: String(localized: "Dictionary")
        case .array: String(localized: "Array")
        case .string: String(localized: "String")
        case .integer, .real: String(localized: "Number")
        case .boolean: String(localized: "Boolean")
        case .date: String(localized: "Date")
        case .data: String(localized: "Data")
        case .readOnly: String(localized: "Read-Only Value")
        }
    }

    var editableText: String? {
        switch self {
        case .string, .integer, .real: summary
        default: nil
        }
    }
}

enum PropertyListStep: Hashable {
    case key(String)
    case index(Int)
}

extension PropertyListValue {
    init(_ object: Any) {
        switch object {
        // Must check CFBoolean before NSNumber so `true` is not serialized back as integer 1.
        case let value as NSNumber where CFGetTypeID(value) == CFBooleanGetTypeID():
            self = .boolean(value.boolValue)
        case let value as NSNumber:
            if CFNumberIsFloatType(value) {
                self = .real(value.doubleValue)
            } else {
                let number = value.int64Value
                self = NSNumber(value: number) == value ? .integer(number) : .readOnly(value.stringValue)
            }
        case let value as String: self = .string(value)
        case let value as Date: self = .date(value)
        case let value as Data: self = .data(value)
        case let value as [Any]: self = .array(value.map(PropertyListValue.init))
        case let value as [String: Any]:
            self = .dictionary(value.sorted { $0.key < $1.key }.map { (key: $0.key, value: PropertyListValue($0.value)) })
        default:
            self = .readOnly(Self.readOnlySummary(object))
        }
    }

    private static func readOnlySummary(_ object: Any) -> String {
        guard let data = try? PropertyListSerialization.data(fromPropertyList: ["value": object], format: .xml, options: 0),
              let xml = String(data: data, encoding: .utf8),
              let key = xml.range(of: "<key>CF$UID</key>"),
              let start = xml.range(of: "<integer>", range: key.upperBound ..< xml.endIndex),
              let end = xml.range(of: "</integer>", range: start.upperBound ..< xml.endIndex),
              let number = UInt64(xml[start.upperBound ..< end.lowerBound])
        else { return String(localized: "Unsupported Value") }
        return "UID \(number)"
    }

    var foundationObject: Any {
        get throws {
            switch self {
            case let .dictionary(pairs):
                return try pairs.reduce(into: [String: Any]()) { $0[$1.key] = try $1.value.foundationObject }
            case let .array(items): return try items.map { try $0.foundationObject }
            case let .string(text): return text
            case let .integer(number): return NSNumber(value: number)
            case let .real(number): return NSNumber(value: number)
            case let .boolean(flag): return NSNumber(value: flag)
            case let .date(date): return date
            case let .data(bytes): return bytes
            case .readOnly: throw CocoaError(.propertyListWriteInvalid)
            }
        }
    }

    subscript(step: PropertyListStep) -> PropertyListValue? {
        switch (self, step) {
        case let (.dictionary(pairs), .key(name)): pairs.first { $0.key == name }?.value
        case let (.array(items), .index(index)): items.indices.contains(index) ? items[index] : nil
        default: nil
        }
    }

    func value(at path: [PropertyListStep]) -> PropertyListValue? {
        path.reduce(self as PropertyListValue?) { $0?[$1] }
    }

    private func updating(_ path: ArraySlice<PropertyListStep>, transform: (PropertyListValue) -> PropertyListValue) -> PropertyListValue {
        guard let step = path.first else { return transform(self) }
        let rest = path.dropFirst()
        switch (self, step) {
        case (.dictionary(var pairs), let .key(name)):
            guard let i = pairs.firstIndex(where: { $0.key == name }) else { return self }
            pairs[i].value = pairs[i].value.updating(rest, transform: transform)
            return .dictionary(pairs)
        case (.array(var items), let .index(index)):
            guard items.indices.contains(index) else { return self }
            items[index] = items[index].updating(rest, transform: transform)
            return .array(items)
        default:
            return self
        }
    }

    func replacing(_ path: [PropertyListStep], with replacement: PropertyListValue?) -> PropertyListValue {
        guard let last = path.last else { return replacement ?? self }
        return updating(path.dropLast()) { parent in
            switch (parent, last) {
            case (.dictionary(var pairs), let .key(name)):
                guard let i = pairs.firstIndex(where: { $0.key == name }) else { return parent }
                if let replacement { pairs[i].value = replacement } else { pairs.remove(at: i) }
                return .dictionary(pairs)
            case (.array(var items), let .index(index)):
                guard items.indices.contains(index) else { return parent }
                if let replacement { items[index] = replacement } else { items.remove(at: index) }
                return .array(items)
            default:
                return parent
            }
        }
    }

    func renaming(_ path: [PropertyListStep], to newKey: String) -> PropertyListValue {
        guard case let .key(name) = path.last else { return self }
        return updating(path.dropLast()) { parent in
            guard case var .dictionary(pairs) = parent,
                  let i = pairs.firstIndex(where: { $0.key == name }),
                  !pairs.contains(where: { $0.key == newKey }) else { return parent }
            pairs[i].key = newKey
            pairs.sort { $0.key < $1.key }
            return .dictionary(pairs)
        }
    }

    func inserting(_ child: PropertyListValue, key: String, into path: [PropertyListStep]) -> PropertyListValue {
        updating(path[...]) { parent in
            switch parent {
            case var .dictionary(pairs):
                guard !pairs.contains(where: { $0.key == key }) else { return parent }
                pairs.append((key: key, value: child))
                pairs.sort { $0.key < $1.key }
                return .dictionary(pairs)
            case var .array(items):
                items.append(child)
                return .array(items)
            default:
                return parent
            }
        }
    }
}
