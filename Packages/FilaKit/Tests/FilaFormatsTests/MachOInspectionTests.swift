@testable import FilaFormats
import Foundation
import Testing

@Suite("Mach-O inspection")
struct MachOInspectionTests {
    @Test
    func `The enhanced inspector decodes real segments, commands and build versions`() throws {
        try withDescriptor(reading: URL(fileURLWithPath: "/bin/ls")) { descriptor in
            let image = try MachOImage(descriptor: descriptor)
            for slice in image.slices {
                let details = try image.inspect(slice)
                #expect(details.loadCommands.contains { $0.hasPrefix("LC_SEGMENT_64") })
                #expect(details.segments.contains { $0.name == "__TEXT" && $0.protections.contains("x") })
                #expect(details.segments.flatMap(\.sections).contains("__text"))
                #expect(details.minimumOS != nil && details.sdk != nil && details.signingIdentifier != nil)
            }
        }
    }

    @Test
    func `An open descriptor remains the source after the pathname disappears`() throws {
        try withScratch { scratch in
            let url = scratch.appendingPathComponent("image")
            try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/ls"), to: url)
            try withDescriptor(reading: url) { descriptor in
                try FileManager.default.removeItem(at: url)
                let image = try MachOImage(descriptor: descriptor)
                #expect(try !image.inspect(try #require(image.slices.first)).segments.isEmpty)
            }
        }
    }

    @Test
    func `Inspection does not read or allocate a large sparse payload`() throws {
        try withScratch { scratch in
            let url = scratch.appendingPathComponent("sparse-image")
            try words([0xFEED_FACF, 0x0100_000C, 0, 1, 0, 0, 0, 0]).write(to: url)
            let descriptor = open(url.path, O_RDWR)
            defer { if descriptor >= 0 { close(descriptor) } }
            #expect(descriptor >= 0)
            try #require(ftruncate(descriptor, 4 * 1024 * 1024 * 1024) == 0)
            let image = try MachOImage(descriptor: descriptor)
            let slice = try #require(image.slices.first)
            let details = try image.inspect(slice)
            #expect(slice.byteCount == 4 * 1024 * 1024 * 1024 && details.loadCommands.isEmpty && details.segments.isEmpty)
        }
    }

    @Test
    func `Truncated headers and command regions return errors`() throws {
        try withScratch { scratch in
            let url = scratch.appendingPathComponent("truncated")
            for bytes in [words([0xFEED_FACF, 0x0100_000C, 0, 1, 1, 24, 0, 0]), words([0xFEED_FACF, 0x0100_000C, 0, 1, 0, 0, 0])] {
                try bytes.write(to: url)
                try withDescriptor(reading: url) { descriptor in
                    #expect(throws: FormatFailure.self) { try MachOImage(descriptor: descriptor) }
                }
            }
        }
    }

    @Test
    func `Big-endian command decoding preserves distinct minimum and SDK versions`() throws {
        try withScratch { scratch in
            let url = scratch.appendingPathComponent("big-endian-object")
            let values: [UInt32] = [0xFEED_FACE, 18, 0, 1, 1, 16, 0, 0x24, 16, 0x000A_0900, 0x000A_0A00]
            try words(values, bigEndian: true).write(to: url)
            try withDescriptor(reading: url) { descriptor in
                let image = try MachOImage(descriptor: descriptor)
                let slice = try #require(image.slices.first)
                #expect(slice.isBigEndian)
                let details = try image.inspect(slice)
                #expect(details.platform == "macOS" && details.minimumOS == "10.9.0" && details.sdk == "10.10.0")
            }
        }
    }

    private func words(_ values: [UInt32], bigEndian: Bool = false) -> Data {
        values.reduce(into: Data()) { data, value in
            var encoded = bigEndian ? value.bigEndian : value.littleEndian
            withUnsafeBytes(of: &encoded) { data.append(contentsOf: $0) }
        }
    }
}
