import AppIntents
import FilaProtocol
import Foundation

@available(iOS 16.0, *)
extension AppIntent {
    func confirm(_ dialog: IntentDialog) async throws {
        if #available(iOS 18.0, *) {
            try await requestConfirmation(dialog: dialog)
        } else {
            try await requestConfirmation()
        }
    }
}

@available(iOS 16.0, *)
struct CreateFolderIntent: AppIntent {
    static var title: LocalizedStringResource = "Create Folder"
    static var description = IntentDescription("Creates a folder, as root, inside another folder.")

    @Parameter(title: "Inside Folder") var parent: String
    @Parameter(title: "Name") var name: String

    static var parameterSummary: some ParameterSummary {
        Summary("Create folder \(\.$name) in \(\.$parent)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<FileEntity> {
        let parent = try IntentSupport.path(parent)
        let path = try IntentSupport.child(of: parent, named: name)
        try await IntentSupport.daemon { try await $0.create(.directory, at: path) }
        IntentSupport.announceChange(in: [parent])
        return try await .result(value: FileEntity(IntentSupport.details(of: path)))
    }
}

@available(iOS 16.0, *)
struct CopyItemIntent: AppIntent {
    static var title: LocalizedStringResource = "Copy Item"
    static var description = IntentDescription("Copies a file or folder into another folder, as root, without replacing anything already there.")

    @Parameter(title: "Item") var path: String
    @Parameter(title: "Into Folder") var destination: String

    static var parameterSummary: some ParameterSummary { Summary("Copy \(\.$path) into \(\.$destination)") }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<FileEntity> {
        let (source, destination, landing) = try await IntentSupport.transfer(path, into: self.destination)
        try await confirm("Copy \(source) into \(destination)?")
        try await IntentSupport.job(
            JobRequest(kind: .copy, sources: [source], destination: destination),
            kind: .copy,
            subtitle: OperationCenter.describe([source], destination: destination),
            announcing: [IntentSupport.path(self.destination)],
        )
        return try await .result(value: FileEntity(IntentSupport.details(of: landing)))
    }
}

@available(iOS 16.0, *)
struct MoveItemIntent: AppIntent {
    static var title: LocalizedStringResource = "Move Item"
    static var description = IntentDescription("Moves a file or folder into another folder, as root, without replacing anything already there.")

    @Parameter(title: "Item") var path: String
    @Parameter(title: "Into Folder") var destination: String

    static var parameterSummary: some ParameterSummary { Summary("Move \(\.$path) into \(\.$destination)") }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<FileEntity> {
        let (source, destination, landing) = try await IntentSupport.transfer(path, into: self.destination)
        try await confirm("Move \(source) into \(destination)?")
        try await IntentSupport.job(
            JobRequest(kind: .move, sources: [source], destination: destination),
            kind: .move,
            subtitle: OperationCenter.describe([source], destination: destination),
            announcing: [IntentSupport.path(self.destination), (IntentSupport.path(path) as NSString).deletingLastPathComponent],
        )
        return try await .result(value: FileEntity(IntentSupport.details(of: landing)))
    }
}

@available(iOS 16.0, *)
struct DeleteItemIntent: AppIntent {
    static var title: LocalizedStringResource = "Delete Item"
    static var description = IntentDescription("Moves a file or folder to the trash, or deletes it permanently.")

    @Parameter(title: "Item") var path: String
    @Parameter(title: "Delete Permanently", default: false) var permanently: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Delete \(\.$path)") { \.$permanently }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let asked = try IntentSupport.path(path)
        let target = try await IntentSupport.details(of: asked).path
        let permanent = permanently || !FileActions.backendHasTrash
        if permanent {
            try await confirm("Permanently delete \(target)? This cannot be undone.")
        } else {
            try await confirm("Move \(target) to the trash?")
        }
        try await IntentSupport.job(
            JobRequest(kind: .delete, sources: [target], useTrash: !permanent),
            kind: permanent ? .delete : .trash,
            subtitle: OperationCenter.describe([target]),
            announcing: [(asked as NSString).deletingLastPathComponent],
        )
        return .result()
    }
}

@available(iOS 16.0, *)
struct WriteTextFileIntent: AppIntent {
    static var title: LocalizedStringResource = "Write Text to File"
    static var description = IntentDescription("Writes text to a file as root, replacing its contents and keeping its permissions, owner and dates.")

    @Parameter(title: "Path") var path: String
    @Parameter(title: "Text") var text: String

    static var parameterSummary: some ParameterSummary { Summary("Write \(\.$text) to \(\.$path)") }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<FileEntity> {
        var path = try IntentSupport.path(path)
        // Only ENOENT means absent; other failures must propagate rather than confirming as Create.
        if var existing = try await IntentSupport.absentOrDetails(of: path) {
            let kind = existing.node.link?.resolvedKind ?? existing.node.kind
            guard kind == .regular else { throw IntentFailure.notAFile(existing.path) }
            if existing.node.kind == .symbolicLink {
                existing = try await IntentSupport.daemon(retryOnDisconnect: true) { [path] link in
                    try await AtomicSave.target(of: path, link: link)
                }
                guard existing.node.kind == .regular else { throw IntentFailure.notAFile(existing.path) }
                path = existing.path
            }
            try await confirm("Replace the contents of \(existing.path)? This cannot be undone.")
        } else {
            try await confirm("Create \(path) with this text?")
        }

        let session = try await IntentSupport.session()
        try await IntentSupport.mapping {
            try await AtomicSave.write(Data(text.utf8), to: path, link: session.link)
        }
        IntentSupport.announceChange(in: [(path as NSString).deletingLastPathComponent])
        return try await .result(value: FileEntity(IntentSupport.details(of: path)))
    }
}
