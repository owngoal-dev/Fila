import AVFoundation
import Foundation

public struct AudioMetadata {
    public var title: String?
    public var artist: String?
    public var album: String?
    public var albumArtist: String?
    public var composer: String?
    public var genre: String?
    public var artwork: Data?
    public var trackNumber: Int?
    public var trackCount: Int?
    public var discNumber: Int?
    public var discCount: Int?

    public static func load(from asset: AVAsset) async -> AudioMetadata {
        var items = await Array(((try? asset.load(.commonMetadata)) ?? []).prefix(256))
        for format in await ((try? asset.load(.availableMetadataFormats)) ?? []).prefix(8) {
            guard items.count < 256 else { break }
            guard !Task.isCancelled else { return AudioMetadata() }
            await items += ((try? asset.loadMetadata(for: format)) ?? []).prefix(256 - items.count)
        }
        return await decode(items)
    }

    static func decode(_ items: [AVMetadataItem]) async -> AudioMetadata {
        var result = AudioMetadata()
        let artworkIDs: Set<AVMetadataIdentifier> = [
            .commonIdentifierArtwork, .iTunesMetadataCoverArt, .id3MetadataAttachedPicture, .quickTimeMetadataArtwork,
        ]
        let textFields: [AVMetadataIdentifier: WritableKeyPath<AudioMetadata, String?>] = [
            .commonIdentifierTitle: \.title, .iTunesMetadataSongName: \.title,
            .id3MetadataTitleDescription: \.title, .quickTimeMetadataTitle: \.title,
            .commonIdentifierArtist: \.artist, .iTunesMetadataArtist: \.artist,
            .id3MetadataLeadPerformer: \.artist, .quickTimeMetadataArtist: \.artist,
            .commonIdentifierAlbumName: \.album, .iTunesMetadataAlbum: \.album,
            .id3MetadataAlbumTitle: \.album, .quickTimeMetadataAlbum: \.album,
            .iTunesMetadataAlbumArtist: \.albumArtist, .id3MetadataBand: \.albumArtist,
            .iTunesMetadataComposer: \.composer, .id3MetadataComposer: \.composer,
            .quickTimeMetadataComposer: \.composer, .quickTimeUserDataComposer: \.composer,
            .iTunesMetadataUserGenre: \.genre, .id3MetadataContentType: \.genre,
            .quickTimeMetadataGenre: \.genre, .quickTimeUserDataGenre: \.genre,
        ]
        func applyPair(_ pair: (number: Int?, count: Int?), isDisc: Bool) {
            if isDisc {
                result.discNumber = result.discNumber ?? pair.number
                result.discCount = result.discCount ?? pair.count
            } else {
                result.trackNumber = result.trackNumber ?? pair.number
                result.trackCount = result.trackCount ?? pair.count
            }
        }
        for item in items.prefix(256) {
            guard !Task.isCancelled else { break }
            guard let identifier = item.identifier else { continue }
            if artworkIDs.contains(identifier) {
                if result.artwork == nil, let data = try? await item.load(.dataValue),
                   !data.isEmpty, data.count <= 16 * 1024 * 1024
                {
                    result.artwork = data
                }
            } else if identifier == .iTunesMetadataTrackNumber || identifier == .iTunesMetadataDiscNumber {
                let pair: (number: Int?, count: Int?) = if let data = try? await item.load(.dataValue), let decoded = numberPair(data: data) {
                    decoded
                } else if let text = try? await item.load(.stringValue) {
                    numberPair(text: text)
                } else {
                    (nil, nil)
                }
                applyPair(pair, isDisc: identifier == .iTunesMetadataDiscNumber)
            } else if let keyPath = textFields[identifier] {
                if result[keyPath: keyPath] == nil, let raw = try? await item.load(.stringValue) {
                    let text = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(8192))
                    if !text.isEmpty { result[keyPath: keyPath] = text }
                }
            } else if identifier == .id3MetadataTrackNumber || identifier == .id3MetadataPartOfASet {
                if let raw = try? await item.load(.stringValue) {
                    let text = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(8192))
                    if !text.isEmpty { applyPair(numberPair(text: text), isDisc: identifier == .id3MetadataPartOfASet) }
                }
            }
        }
        return result
    }

    static func numberPair(data: Data) -> (number: Int?, count: Int?)? {
        guard data.count >= 6 else { return nil }
        let bytes = Array(data.prefix(6))
        let number = Int(bytes[2]) << 8 | Int(bytes[3])
        let count = Int(bytes[4]) << 8 | Int(bytes[5])
        return (number > 0 ? number : nil, count > 0 ? count : nil)
    }

    static func numberPair(text: String) -> (number: Int?, count: Int?) {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        func positive(_ value: Substring?) -> Int? {
            guard let value, let number = Int(value.trimmingCharacters(in: .whitespaces)), number > 0 else { return nil }
            return number
        }
        return (positive(parts.first), parts.count == 2 ? positive(parts.last) : nil)
    }
}
