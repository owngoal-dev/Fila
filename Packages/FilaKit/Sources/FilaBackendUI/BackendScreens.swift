#if canImport(UIKit)
    import FilaBackendKit
    import UIKit
    import UniformTypeIdentifiers

    @MainActor
    public protocol ApplicationArtwork: AnyObject {
        var placeholder: UIImage? { get }
        func cachedIcon(for identifier: String?) -> UIImage?
        func icon(for identifier: String?) async -> UIImage?
    }

    @MainActor
    public protocol BackendShell: AnyObject {
        func browser(for location: BackendLocation) -> UIViewController?
        func filePicker(fileTypes: Set<String>?, chosen: @escaping (URL) -> Void) -> UIViewController
        func saveDestinationPicker(fileName: String, chosen: @escaping (URL) -> Void) -> UIViewController
        func presentSheet(_ controller: UIViewController, from presenter: UIViewController)
        func stage(_ path: String) async throws -> URL
        func copy(_ source: URL, into directory: String, subtitle: String) async throws
        func delete(_ path: String, subtitle: String) async throws
        func toast(_ text: String)
        func alert(title: String, message: String)
        func confirmPermanentDeletion(from presenter: UIViewController, title: String, message: String, confirmTitle: String, confirmed: @escaping () -> Void)
        func failureText(for error: Error) -> String
        func makeWorkspace() async throws -> URL
        /// Downloads one file into a workspace as a background task.
        func fetch(_ item: FileLocation, into workspace: URL, named name: String) async throws
        /// Saves one file on this device as a background task and reports the result.
        func save(_ item: FileLocation, as name: String, into directory: String, from presenter: UIViewController)
        /// Fila's own artwork for the file name extension; never a preview of the contents.
        func fileIcon(named name: String, isDirectory: Bool) -> UIImage?
        func rootArtwork(for root: BackendRoot) -> UIImage?
        func withProgress<T: Sendable>(
            title: String,
            message: String,
            cancellable: Bool,
            from presenter: UIViewController,
            operation: @escaping @MainActor (_ update: @escaping @MainActor (String) -> Void) async throws -> T,
        ) async throws -> T
        func preview(_ file: URL, title: String, from presenter: UIViewController, released: @escaping () -> Void)
        func open(_ location: BackendLocation)
        var favoritesMenu: UIMenu { get }
        var placesMenu: UIMenu { get }
        func presentSettings(from presenter: UIViewController)
        var clipboard: BackendClipboardSummary? { get }
        func takeToClipboard(_ items: [FileLocation], cut: Bool)
        func paste(into destination: FileLocation, mode: TransferMode, from presenter: UIViewController)
        func presentClipboard(from presenter: UIViewController)
        func clearClipboard()
        func drop(_ items: [UIDragItem], into destination: FileLocation, from presenter: UIViewController)
        func receiveFiles(_ items: [UIDragItem], conformingTo types: [UTType], from presenter: UIViewController, _ receive: @escaping @MainActor ([String]) async -> Void)
    }

    public struct BackendClipboardSummary: Equatable, Sendable {
        public let count: Int
        public let isCut: Bool
        public let isPasting: Bool

        public init(count: Int, isCut: Bool, isPasting: Bool) {
            self.count = count
            self.isCut = isCut
            self.isPasting = isPasting
        }
    }

    public extension UITableView {
        func reloadWithAnimation() {
            UIView.transition(with: self, duration: 0.2, options: .transitionCrossDissolve) {
                self.reloadData()
            }
        }
    }

    public enum BackendScreens {
        public static var shell: (any BackendShell)?
    }
#endif
