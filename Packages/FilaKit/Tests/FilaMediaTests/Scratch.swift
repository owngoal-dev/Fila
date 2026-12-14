import Foundation

func withScratch(_ body: (URL) throws -> Void) throws {
    let directory = try makeScratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(directory)
}

func withScratchAsync(_ body: (URL) async throws -> Void) async throws {
    let directory = try makeScratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    try await body(directory)
}

private func makeScratch() throws -> URL {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("fila-media-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

struct OpenFailed: Error { var path: String, code: Int32 }

func openForReading(_ url: URL) throws -> Int32 {
    let descriptor = open(url.path, O_RDONLY)
    guard descriptor >= 0 else { throw OpenFailed(path: url.path, code: errno) }
    return descriptor
}

@discardableResult
func withDescriptor<Result>(reading url: URL, _ body: (Int32) throws -> Result) throws -> Result {
    let descriptor = try openForReading(url)
    defer { close(descriptor) }
    return try body(descriptor)
}
