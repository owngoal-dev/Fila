#if os(iOS)
    import AVFoundation
    import FilaClient
    import FilaLog
    import FilaMedia
    import FilaProtocol
    import Foundation

    public extension MusicLibraryEditor {
        static let audioExtensions: Set<String> = ["mp3", "m4a", "aac", "wav", "aif", "aiff", "aifc", "caf", "flac"]
        private static let importDirectory = "/var/mobile/Media/iTunes_Control/Music/F00"

        func importTrack(from path: String, files: any MusicLibraryFiles) async throws -> [MusicLibraryTrack] {
            try await authorize()
            let native = try nativeLibrary()
            let staged = try await files.stage(path)
            defer {
                do { try FileManager.default.removeItem(at: staged.deletingLastPathComponent()) }
                catch { FilaLog.error("Music import staging cleanup failed: \(error)") }
            }
            let asset = AVURLAsset(url: staged)
            guard try await asset.load(.isPlayable),
                  try await !asset.load(.hasProtectedContent),
                  try await !asset.loadTracks(withMediaType: .audio).isEmpty,
                  try await asset.loadTracks(withMediaType: .video).isEmpty
            else {
                throw error(String(localized: "Choose a playable audio file without copy protection.", bundle: MusicLibraryBackend.bundle))
            }
            let duration = try await asset.load(.duration).seconds
            guard duration.isFinite, duration > 0, duration < Double(Int64.max) / 1000 else {
                throw error(String(localized: "This audio file could not be read. Choose another file.", bundle: MusicLibraryBackend.bundle))
            }
            var metadata: [String: Any] = [
                "Title": URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent,
                "TotalTime": NSNumber(value: Int64(duration * 1000)),
            ]
            let tags = try await MusicImportMetadata.read(from: asset)
            for (key, value) in tags.strings { metadata[key] = value }
            for (key, value) in tags.numbers { metadata[key] = NSNumber(value: value) }
            if let artwork = tags.artwork { metadata["Artwork"] = artwork }

            let name = UUID().uuidString + "." + staged.pathExtension.lowercased()
            let source = staged.deletingLastPathComponent().appendingPathComponent(name)
            try FileManager.default.moveItem(at: staged, to: source)
            let link = files.access
            for directory in [(Self.importDirectory as NSString).deletingLastPathComponent, Self.importDirectory] {
                do {
                    guard try await link.details(of: directory).node.kind == .directory else {
                        throw FilaFailure(code: .operationFailed, systemError: ENOTDIR, path: directory)
                    }
                    continue
                } catch let failure as FilaFailure where failure.systemError == ENOENT {}
                do { try await link.create(.directory, at: directory) }
                catch let failure as FilaFailure where failure.systemError == EEXIST {
                    guard try await link.details(of: directory).node.kind == .directory else { throw failure }
                }
            }
            let destination = Self.importDirectory + "/" + name
            try await files.copy(source, into: Self.importDirectory, subtitle: URL(fileURLWithPath: path).lastPathComponent)
            var preserveImportedFile = false
            let identifier: Int64
            do {
                try Task.checkCancellation()
                try await link.setAttributes(.newItemDefaults, at: destination)
                do { identifier = try native.importFile(atPath: destination, metadata: metadata).int64Value }
                catch {
                    let info = (error as NSError).userInfo
                    preserveImportedFile = info["PreserveImportedFile"] as? Bool == true
                    FilaLog.error("Music library import failed: \(error)")
                    if info["ImportCommitted"] as? Bool == true {
                        throw self.error(String(
                            localized: "“\(URL(fileURLWithPath: path).lastPathComponent)” was added to the music library, but not completely. Delete it from the list before importing it again.",
                            bundle: MusicLibraryBackend.bundle,
                        ))
                    }
                    if info["ImportCommitUnknown"] as? Bool == true {
                        throw self.error(String(
                            localized: "The music library may now hold an incomplete entry for “\(URL(fileURLWithPath: path).lastPathComponent)”, which the list may not show. Importing the file again could add the song twice.",
                            bundle: MusicLibraryBackend.bundle,
                        ))
                    }
                    throw self.error(String(localized: "The music library could not import this file. Try again.", bundle: MusicLibraryBackend.bundle))
                }
            } catch {
                if preserveImportedFile { throw error }
                do { try await files.delete(destination, subtitle: name) }
                catch { FilaLog.error("Music import cleanup failed at \(destination): \(error)") }
                throw error
            }
            do {
                return try await tracks(confirming: identifier, present: true)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                FilaLog.warning("Music import of \(identifier) committed; the list has not caught up: \(error)")
                return (try? await tracks()) ?? []
            }
        }
    }
#endif
