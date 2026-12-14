import CArchiveLocale
import Darwin

// libarchive converts UTF-8 names via the thread's CTYPE locale; scope UTF-8 per C call.
func withArchiveLocale<T>(_ body: () throws -> T) throws -> T {
    guard let locale = ["UTF-8", "en_US.UTF-8", "C.UTF-8"].lazy.compactMap({ (name: String) in newlocale(LC_CTYPE_MASK, name, nil) }).first else {
        return try body()
    }
    let previous = uselocale(locale)
    defer { uselocale(previous); freelocale(locale) }
    return try body()
}
