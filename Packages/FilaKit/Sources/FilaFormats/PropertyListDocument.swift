import Foundation

public indirect enum PropertyListValue: Sendable, Hashable {
    case boolean(Bool)
    case integer(Int64)
    case real(Double)
    case string(String)
    case date(Date)
    case data(Data)
    case array([PropertyListValue])
    case dictionary([String: PropertyListValue])
    case unrepresentable(String)

    init(propertyList object: Any) throws {
        switch object {
        case let value as String: self = .string(value)
        case let value as Date: self = .date(value)
        case let value as Data: self = .data(value)
        case let value as NSNumber:
            if CFGetTypeID(value) == CFBooleanGetTypeID() {
                self = .boolean(value.boolValue)
            } else if value.isFloatingPoint {
                self = .real(value.doubleValue)
            } else {
                let number = value.int64Value
                self = NSNumber(value: number) == value ? .integer(number) : .unrepresentable(value.stringValue)
            }
        case let value as [Any]: self = try .array(value.map(PropertyListValue.init(propertyList:)))
        case let value as [String: Any]: self = try .dictionary(value.mapValues(PropertyListValue.init(propertyList:)))
        default: throw FormatFailure.unsupported("it contains a value a property list cannot hold")
        }
    }

    var propertyListObject: Any {
        switch self {
        case let .boolean(value): value as NSNumber
        case let .integer(value): NSNumber(value: value)
        case let .real(value): NSNumber(value: value)
        case let .string(value): value
        case let .date(value): value
        case let .data(value): value
        case let .array(value): value.map(\.propertyListObject)
        case let .dictionary(value): value.mapValues(\.propertyListObject)
        case let .unrepresentable(text): text
        }
    }

    var containsUnrepresentable: Bool {
        switch self {
        case .unrepresentable: true
        case let .array(values): values.contains(where: \.containsUnrepresentable)
        case let .dictionary(values): values.values.contains(where: \.containsUnrepresentable)
        default: false
        }
    }
}

private extension NSNumber {
    var isFloatingPoint: Bool {
        let encoding = objCType.pointee
        return encoding == UInt8(ascii: "f") || encoding == UInt8(ascii: "d")
    }
}

public enum PropertyListPathComponent: Sendable, Hashable {
    case key(String)
    case index(Int)
}

public extension PropertyListValue {
    subscript(path: [PropertyListPathComponent]) -> PropertyListValue? {
        get { PropertyListValue.value(at: path[...], in: self) }
        set { self = PropertyListValue.replacing(path[...], in: self, with: newValue) }
    }

    private static func value(at path: ArraySlice<PropertyListPathComponent>, in value: PropertyListValue) -> PropertyListValue? {
        guard let head = path.first else { return value }
        switch (head, value) {
        case let (.key(name), .dictionary(entries)):
            return entries[name].flatMap { self.value(at: path.dropFirst(), in: $0) }
        case let (.index(position), .array(elements)) where elements.indices.contains(position):
            return self.value(at: path.dropFirst(), in: elements[position])
        default:
            return nil
        }
    }

    private static func replacing(
        _ path: ArraySlice<PropertyListPathComponent>,
        in value: PropertyListValue,
        with replacement: PropertyListValue?,
    ) -> PropertyListValue {
        guard let head = path.first else { return replacement ?? value }
        let rest = path.dropFirst()
        switch (head, value) {
        case let (.key(name), .dictionary(entries)):
            var entries = entries
            if rest.isEmpty {
                entries[name] = replacement
            } else if let child = entries[name] {
                entries[name] = replacing(rest, in: child, with: replacement)
            }
            return .dictionary(entries)
        case let (.index(position), .array(elements)):
            var elements = elements
            if rest.isEmpty {
                if let replacement {
                    if elements.indices.contains(position) { elements[position] = replacement }
                    else if position == elements.count { elements.append(replacement) }
                } else if elements.indices.contains(position) {
                    elements.remove(at: position)
                }
            } else if elements.indices.contains(position) {
                elements[position] = replacing(rest, in: elements[position], with: replacement)
            }
            return .array(elements)
        default:
            return value
        }
    }
}

public struct PropertyListDocument: Sendable, Hashable {
    public enum Format: Sendable, Hashable { case binary, xml, openStep }

    public var format: Format
    public var root: PropertyListValue
    public static let maximumByteCount = PreviewLimits.textByteCount

    public init(descriptor: Int32, maximumByteCount: Int64 = PropertyListDocument.maximumByteCount) throws {
        let reader = try DescriptorReader(descriptor: descriptor)
        guard reader.byteCount <= maximumByteCount else {
            throw FormatFailure.tooLarge(byteCount: reader.byteCount, limit: maximumByteCount)
        }
        try self.init(data: reader.read(at: 0, count: Int(reader.byteCount)))
    }

    public init(data: Data) throws {
        var serializationFormat = PropertyListSerialization.PropertyListFormat.xml
        let object = try PropertyListBudget.parse(data, format: &serializationFormat)
        root = try PropertyListValue(propertyList: object)
        format = switch serializationFormat {
        case .binary: .binary
        case .openStep: .openStep
        default: .xml
        }
    }

    public init(root: PropertyListValue, format: Format = .xml) {
        self.root = root
        self.format = format
    }

    public func serialized(as format: Format) throws -> Data {
        guard format != .openStep else {
            throw FormatFailure.unsupported("OpenStep property lists can be read but not written")
        }
        guard !root.containsUnrepresentable else {
            throw FormatFailure.unsupported(String(localized: "an integer outside the signed 64-bit range", bundle: .module))
        }
        let serializationFormat: PropertyListSerialization.PropertyListFormat = format == .binary ? .binary : .xml
        do {
            return try PropertyListBudget.serialize(root.propertyListObject, format: serializationFormat)
        } catch let failure as FormatFailure {
            throw failure
        } catch {
            throw FormatFailure.damaged("these changes could not be written")
        }
    }

    public func serialized() throws -> Data { try serialized(as: format) }
}
