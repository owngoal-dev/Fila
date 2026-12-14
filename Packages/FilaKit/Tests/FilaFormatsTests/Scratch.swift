@testable import FilaFormats
import FilaProtocol
import Foundation

func withScratch(_ body: (URL) throws -> Void) throws {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("fila-formats-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(directory)
}

struct OpenFailed: Error {
    var path: String
    var code: Int32
}

func openForReading(_ url: URL) throws -> Int32 {
    let descriptor = open(url.path, O_RDONLY)
    guard descriptor >= 0 else { throw OpenFailed(path: url.path, code: errno) }
    return descriptor
}

func openForWriting(_ url: URL) throws -> Int32 {
    let descriptor = open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    guard descriptor >= 0 else { throw OpenFailed(path: url.path, code: errno) }
    return descriptor
}

@discardableResult
func withDescriptor<Result>(reading url: URL, _ body: (Int32) throws -> Result) throws -> Result {
    let descriptor = try openForReading(url)
    defer { close(descriptor) }
    return try body(descriptor)
}

@discardableResult
func withDescriptor<Result>(writing url: URL, _ body: (Int32) throws -> Result) throws -> Result {
    let descriptor = try openForWriting(url)
    defer { close(descriptor) }
    return try body(descriptor)
}

func writeArchive(
    _ url: URL,
    format: ArchiveFormat = .zip,
    zipCompression: ZipCompression = .balanced,
    encryption: ZipEncryption = .aes256,
    password: String? = nil,
    _ body: (ArchiveWriter) throws -> Void,
) throws {
    try withDescriptor(writing: url) { descriptor in
        let writer = try ArchiveWriter(
            descriptor: descriptor, format: format, zipCompression: zipCompression, encryption: encryption, password: password,
        )
        try body(writer)
        try writer.finish()
    }
}

@discardableResult
func readArchive<Result>(_ url: URL, name: String? = nil, password: String? = nil, _ body: (ArchiveReader) throws -> Result) throws -> Result {
    try withDescriptor(reading: url) { try body(try ArchiveReader(descriptor: $0, name: name, password: password)) }
}

func listArchive(_ url: URL) throws -> [ArchiveEntry] {
    try withDescriptor(reading: url) { try ArchiveReader.list(descriptor: $0) }
}

func samplePayload(byteCount: Int) -> Data {
    Data((0 ..< byteCount).map { UInt8(($0 &* 7 &+ $0 / 251) % 199) })
}
