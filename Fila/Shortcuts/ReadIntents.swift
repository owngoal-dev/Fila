import AppIntents
import FilaProtocol
import Foundation

@available(iOS 16.0, *)
struct OpenPathIntent: AppIntent {
    static var title: LocalizedStringResource = "Open in Fila"
    static var description = IntentDescription("Opens a folder — or the folder holding a file — in Fila.")
    static var openAppWhenRun: Bool { true }

    @Parameter(title: "Path", default: "/") var path: String

    static var parameterSummary: some ParameterSummary { Summary("Open \(\.$path) in Fila") }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await IntentSupport.navigate("open", ["path": IntentSupport.path(path)])
        return .result()
    }
}

@available(iOS 16.0, *)
struct RevealItemIntent: AppIntent {
    static var title: LocalizedStringResource = "Reveal in Fila"
    static var description = IntentDescription("Opens the folder that contains this item and selects it.")
    static var openAppWhenRun: Bool { true }

    @Parameter(title: "Path") var path: String

    static var parameterSummary: some ParameterSummary { Summary("Reveal \(\.$path) in Fila") }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await IntentSupport.navigate("reveal", ["path": IntentSupport.path(path)])
        return .result()
    }
}

@available(iOS 16.0, *)
enum AppContainerKind: String, AppEnum {
    case bundle
    case data

    static var typeDisplayRepresentation: TypeDisplayRepresentation { TypeDisplayRepresentation(name: "Container") }
    static var caseDisplayRepresentations: [AppContainerKind: DisplayRepresentation] = [
        .bundle: DisplayRepresentation(title: "Bundle"),
        .data: DisplayRepresentation(title: "Data"),
    ]
}

@available(iOS 16.0, *)
struct OpenAppContainerIntent: AppIntent {
    static var title: LocalizedStringResource = "Open App Container"
    static var description = IntentDescription("Opens an installed app's bundle or data container in Fila, by bundle identifier.")
    static var openAppWhenRun: Bool { true }

    @Parameter(title: "Bundle Identifier") var bundleIdentifier: String
    @Parameter(title: "Container", default: .bundle) var container: AppContainerKind

    static var parameterSummary: some ParameterSummary {
        Summary("Open the \(\.$container) container of \(\.$bundleIdentifier)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let identifier = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard FilaLink.isBundleIdentifier(identifier) else {
            throw IntentFailure.invalidBundleIdentifier(bundleIdentifier)
        }
        let target: FilaLink.AppContainer = switch container {
        case .bundle: .bundle
        case .data: .data
        }
        try await IntentSupport.navigate("app", ["bundle": identifier, "container": target.rawValue])
        return .result()
    }
}

@available(iOS 16.0, *)
struct GetItemPropertiesIntent: AppIntent {
    static var title: LocalizedStringResource = "Get File Info"
    static var description = IntentDescription("Reads an item's size, dates, permissions and owner, as root.")

    @Parameter(title: "Path") var path: String

    static var parameterSummary: some ParameterSummary { Summary("Get info about \(\.$path)") }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<FileEntity> {
        try await .result(value: FileEntity(IntentSupport.details(of: IntentSupport.path(path))))
    }
}

@available(iOS 16.0, *)
struct ListDirectoryIntent: AppIntent {
    static var title: LocalizedStringResource = "List Folder"
    static var description = IntentDescription("Lists the contents of a folder for use in other Fila actions.")

    @Parameter(title: "Folder", default: "/") var path: String
    @Parameter(title: "Include Hidden Items", default: false) var includesHidden: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("List \(\.$path)") { \.$includesHidden }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[FileEntity]> {
        let directory = try IntentSupport.path(path)
        let session = try await IntentSupport.session()
        var entries: [FileEntity] = []
        try await IntentSupport.mapping {
            for try await page in DirectoryReader.pages(in: directory, session: session) {
                for node in page where includesHidden || !node.isHidden {
                    entries.append(FileEntity(directory: directory, node: node))
                }
                guard entries.count <= IntentSupport.listEntryLimit else {
                    throw IntentFailure.tooManyEntries(directory)
                }
            }
        }
        return .result(value: entries)
    }
}

@available(iOS 16.0, *)
struct FindFilesIntent: AppIntent {
    static var title: LocalizedStringResource = "Find Files"
    static var description = IntentDescription("Searches a folder and its subfolders for names containing the text you enter.")

    @Parameter(title: "Name Contains") var query: String
    @Parameter(title: "Starting Folder", default: "/") var path: String
    @Parameter(title: "Maximum Results", default: 100, inclusiveRange: (1, 100)) var limit: Int

    static var parameterSummary: some ParameterSummary {
        Summary("Find \(\.$query) in \(\.$path)") { \.$limit }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[FileEntity]> {
        let root = try IntentSupport.path(path)
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard FilaLink.isPlausibleQuery(needle) else { throw IntentFailure.invalidSearch(query) }
        let session = try await IntentSupport.session()
        var found: [FileEntity] = []
        await FileSearch.run(root: root, needle: needle, session: session, limit: min(limit, FileSearch.resultLimit)) { _ in } onHit: { hit in
            found.append(FileEntity(directory: hit.directory, node: hit.node))
        }
        return .result(value: found)
    }
}

@available(iOS 16.0, *)
struct ReadTextFileIntent: AppIntent {
    static var title: LocalizedStringResource = "Get Text from File"
    static var description = IntentDescription("Reads a text file as root and returns its contents.")

    @Parameter(title: "Path") var path: String

    static var parameterSummary: some ParameterSummary { Summary("Get text from \(\.$path)") }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let path = try IntentSupport.path(path)
        let details = try await IntentSupport.details(of: path)
        let kind = details.node.link?.resolvedKind ?? details.node.kind
        guard kind == .regular else { throw IntentFailure.notAFile(path) }

        let session = try await IntentSupport.session()
        let data = try await IntentSupport.mapping {
            try await session.read(path, limit: IntentSupport.textByteLimit + 1)
        }
        guard data.count <= IntentSupport.textByteLimit else { throw IntentFailure.tooLarge(path) }
        guard let text = String(data: data, encoding: .utf8) else { throw IntentFailure.notText(path) }
        return .result(value: text)
    }
}
