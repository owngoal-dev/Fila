import CoreGraphics
import Foundation

enum PDFRasterBudget {
    static let pixelCount: Int = 64_000_000
    static let maximumDepth = 8
    static let maximumEntryCount = 4096
    static let maximumAncestorCount = 32

    static func fits(_ page: CGPDFPage) -> Bool {
        guard let dictionary = page.dictionary else { return false }
        var walk = Walk()
        var node: CGPDFDictionaryRef? = dictionary
        for _ in 0 ..< maximumAncestorCount {
            guard let current = node else { return true }
            var resources: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(current, "Resources", &resources), let resources {
                return walk.visit(resources: resources, depth: 0)
            }
            var parent: CGPDFDictionaryRef?
            node = CGPDFDictionaryGetDictionary(current, "Parent", &parent) ? parent : nil
        }
        return false
    }

    private struct Walk {
        var remainingPixels = PDFRasterBudget.pixelCount
        var remainingEntries = PDFRasterBudget.maximumEntryCount

        mutating func visit(resources: CGPDFDictionaryRef, depth: Int) -> Bool {
            guard depth <= PDFRasterBudget.maximumDepth else { return false }
            for category in ["XObject", "Pattern", "Font"] {
                var entries: CGPDFDictionaryRef?
                guard CGPDFDictionaryGetDictionary(resources, category, &entries), let entries else { continue }
                for object in Self.values(of: entries) {
                    remainingEntries -= 1
                    guard remainingEntries >= 0, visit(object, depth: depth) else { return false }
                }
            }
            return true
        }

        private mutating func visit(_ object: CGPDFObjectRef, depth: Int) -> Bool {
            var stream: CGPDFStreamRef?, plain: CGPDFDictionaryRef?
            let dictionary: CGPDFDictionaryRef
            if CGPDFObjectGetValue(object, .stream, &stream), let stream, let streamDictionary = CGPDFStreamGetDictionary(stream) {
                dictionary = streamDictionary
            } else if CGPDFObjectGetValue(object, .dictionary, &plain), let plain {
                dictionary = plain
            } else {
                return true
            }
            switch Self.name(dictionary, "Subtype") {
            case "Image":
                guard charge(dictionary) else { return false }
                for key in ["SMask", "Mask"] {
                    var mask: CGPDFStreamRef?
                    if CGPDFDictionaryGetStream(dictionary, key, &mask), let mask, let maskDictionary = CGPDFStreamGetDictionary(mask) {
                        guard charge(maskDictionary) else { return false }
                    }
                }
                return true
            case "Form", "Type3", nil:
                var resources: CGPDFDictionaryRef?
                guard CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources), let resources else { return true }
                return visit(resources: resources, depth: depth + 1)
            default:
                return true
            }
        }

        private mutating func charge(_ image: CGPDFDictionaryRef) -> Bool {
            var width: CGPDFInteger = 0, height: CGPDFInteger = 0
            guard CGPDFDictionaryGetInteger(image, "Width", &width),
                  CGPDFDictionaryGetInteger(image, "Height", &height),
                  width > 0, height > 0, width <= 32768, height <= 32768,
                  width * height <= remainingPixels
            else { return false }
            remainingPixels -= width * height
            return true
        }

        private static func values(of dictionary: CGPDFDictionaryRef) -> [CGPDFObjectRef] {
            var values: [CGPDFObjectRef] = []
            CGPDFDictionaryApplyBlock(dictionary, { _, value, _ in
                values.append(value)
                return values.count <= PDFRasterBudget.maximumEntryCount
            }, nil)
            return values
        }

        private static func name(_ dictionary: CGPDFDictionaryRef, _ key: String) -> String? {
            var name: UnsafePointer<CChar>?
            guard CGPDFDictionaryGetName(dictionary, key, &name), let name else { return nil }
            return String(cString: name)
        }
    }
}
