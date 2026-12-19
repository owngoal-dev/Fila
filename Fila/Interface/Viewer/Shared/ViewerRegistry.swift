import AlertController
import FilaBackendUI
import FilaClient
import FilaFormats
import FilaLog
import FilaProtocol
import SnapKit
import Then
import UIKit

enum ViewerRegistry {
    @MainActor
    static func makeViewer(
        for details: FileDetails,
        link: any LocalFileAccess,
        gallery: ImageGallery? = nil,
    ) async -> UIViewController? {
        let kind = details.node.kind == .symbolicLink ? details.node.link?.resolvedKind : details.node.kind
        guard kind == .regular else { return nil }
        let viewer = ViewerContainerViewController(details: details, link: link, gallery: gallery)
        await viewer.prepare()
        return viewer
    }

    static func viewer(
        for format: FileFormat,
        details: FileDetails,
        file: DescriptorFile,
        link: any LocalFileAccess,
        gallery: ImageGallery?,
    ) -> UIViewController {
        switch format {
        case .propertyList: PropertyListEditorViewController(details: details, file: file, link: link)
        case .machO: MachOInspectorViewController(details: details, file: file, link: link)
        case .archive: ArchiveBrowserViewController(details: details, file: file, link: link)
        case .image: ImageViewerViewController(details: details, file: file, gallery: gallery)
        case .audio:
            if FileFormat.isCoreAudio(head: (try? file.read(at: 0, count: 8)) ?? Data(), name: details.path) {
                CoreAudioPlayerViewController(details: details, file: file)
            } else {
                MediaPlayerViewController(details: details, file: file, isAudio: true)
            }
        case .video: MediaPlayerViewController(details: details, file: file, isAudio: false)
        case .pdf: PDFViewerViewController(details: details, file: file)
        case .document: DocumentViewerViewController(details: details, file: file)
        case .text: TextViewerViewController(details: details, file: file, link: link)
        case .sqlite, .binary: HexViewerViewController(details: details, file: file)
        }
    }
}

final class ViewerContainerViewController: TabContentViewController {
    var childMenuElements: [UIMenuElement] = []
    var confirmReplacement: ((_ prepareToPresent: () -> Void, _ replace: @escaping () -> Void) -> Void)?

    private var details: FileDetails
    private let link: any LocalFileAccess
    private var gallery: ImageGallery?
    private lazy var status = StatusView(content: .loading(
        String(localized: "Opening…"),
        detail: fileName + " · " + FilePresentation.byteLabel(details.node.size),
    ))
    private var child: UIViewController?
    private var detectedFormat: FileFormat?
    private lazy var menuItem = UIBarButtonItem.viewerMenu()

    private var fileName: String { (details.path as NSString).lastPathComponent }

    init(details: FileDetails, link: any LocalFileAccess, gallery: ImageGallery? = nil) {
        self.details = details
        self.link = link
        self.gallery = gallery
        super.init(nibName: nil, bundle: nil)
        title = fileName
        trailingNavigationItems = [menuItem]
        menuItem.isEnabled = false
        decorationSource = LocalPathDecoration(path: details.path, icon: FilePresentation.image(for: details.node))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        view.addSubview(status)
        status.snp.makeConstraints { $0.edges.equalToSuperview() }
    }

    fileprivate func prepare() async {
        loadViewIfNeeded()
        do {
            let file = try await DescriptorFile.open(details.path, link: link)
            let head = try file.read(at: 0, count: FileFormat.detectionByteCount)
            var format = FileFormat.detect(head: head, name: fileName)
            // Empty or oversized documents fall back to content-based detection (e.g. RTF -> text, huge docx -> archive).
            if format == .document, file.byteCount == 0
                || (try? PreviewLimits.validate(byteCount: file.byteCount, format: format)) == nil
            {
                format = FileFormat.detect(head: head, name: "")
            }
            FilaLog.info("open \(details.path) as \(format) (\(details.node.size) bytes)")
            try present(format: format, file: file)
        } catch {
            let description = (error as? FilaFailure).map { FilaLog.describe($0) } ?? "\(error)"
            FilaLog.warning("open \(details.path) failed: \(description)")
            present(failure: error)
        }
    }

    private func present(format: FileFormat, file: DescriptorFile) throws {
        try PreviewLimits.validate(byteCount: file.byteCount, format: format)
        detectedFormat = format
        // Clear before embedding because the child sets these during viewDidLoad.
        childMenuElements = []
        confirmReplacement = nil
        embed(ViewerRegistry.viewer(for: format, details: details, file: file, link: link, gallery: gallery))
        refreshBarItems()
        menuItem.isEnabled = true
    }

    private func present(failure: Error) {
        let message = FailureMessage.text(for: failure)
        if canChangePermissions(after: failure) {
            present(failurePage: ViewerFailureViewController(
                message: message + "\n\n" + String(localized: "Change the file's permissions in Properties, then open it again."),
                button: String(localized: "Change Permissions…"),
            ) { [weak self] in self?.showProperties() })
        } else {
            present(failurePage: ViewerFailureViewController(message: message))
        }
    }

    private func present(failurePage: ViewerFailureViewController) {
        childMenuElements = []
        confirmReplacement = nil
        embed(failurePage)
        refreshBarItems()
        menuItem.isEnabled = true
    }

    private func embed(_ controller: UIViewController) {
        status.removeFromSuperview()
        if let child {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        child = controller
        embedViewerChild(controller)
    }

    func refreshBarItems() {
        let item = child?.navigationItem
        navigationItem.title = item?.title ?? fileName
        navigationItem.prompt = nil
        trailingNavigationItems = ((child as? TabContentViewController)?.trailingNavigationItems ?? []) + [menuItem]
        navigationItem.hidesBackButton = item?.hidesBackButton ?? false
        let leadingItems = item?.leftBarButtonItems ?? []
        if let shell, shell.content.visibleTop === self {
            // Compose child exit and shell controls in one assignment so viewWillAppear keeps Back.
            shell.configureSidebarButton(for: self, leadingItems: leadingItems)
        } else if (navigationItem.leftBarButtonItems ?? []) != leadingItems {
            navigationItem.leftBarButtonItems = leadingItems.isEmpty ? nil : leadingItems
        }
        navigationItem.scrollEdgeAppearance = item?.scrollEdgeAppearance
        isModalInPresentation = child?.isModalInPresentation ?? false
        navigationController?.isModalInPresentation = isModalInPresentation

        var choices: [FileFormat] = [.text, .binary, .propertyList, .machO, .archive, .image]
        if FileFormat.documentMIMEType(name: fileName) != nil { choices.append(.document) }
        let openAs = UIMenu(
            title: String(localized: "Open As"),
            image: UIImage(systemName: "doc.text.magnifyingglass"),
            options: .singleSelection,
            children: choices.map { format in
                UIAction(title: Self.name(of: format), state: format == detectedFormat ? .on : .off) { [weak self] _ in
                    self?.reopen(as: format)
                }
            },
        )
        menuItem.menu = UIMenu(
            children: fileMenuElements(
                presenting: self,
                additional: childMenuElements + [openAs],
                trailing: [settingsMenuElement],
            ),
        )
    }

    func follow(_ details: FileDetails?, galleryIndex: Int) {
        guard var gallery, gallery.names.indices.contains(galleryIndex) else { return }
        gallery.index = galleryIndex
        self.gallery = gallery
        if let details {
            self.details = details
            decorationSource = LocalPathDecoration(path: details.path, icon: FilePresentation.image(for: details.node))
        } else {
            decorationSource = LocalPathDecoration(path: gallery.path(at: galleryIndex), icon: nil)
        }
        title = child?.title ?? fileName
        refreshBarItems()
        menuItem.isEnabled = details != nil
    }

    func fileMenuElements(
        presenting presenter: UIViewController,
        additional: [UIMenuElement] = [],
        trailing: [UIMenuElement] = [],
    ) -> [UIMenuElement] {
        let directory = URL(fileURLWithPath: details.path).deletingLastPathComponent().path
        let actions = FileActions(presenter: presenter, directory: directory) { [weak self, weak presenter] in
            guard let self, let presenter, let navigation = navigationController,
                  navigation.topViewController === presenter,
                  let index = navigation.viewControllers.firstIndex(where: { $0 === self }), index > 0 else { return }
            navigation.popToViewController(navigation.viewControllers[index - 1], animated: true)
        }
        return actions.menuElements(
            for: details.path,
            node: details.node,
            additional: additional,
            trailing: trailing,
            offersExtraction: detectedFormat != .archive,
            confirm: { [weak self, weak presenter] action in
                guard let self, menuItem.isEnabled else { return }
                let perform = { [weak self, weak presenter] in
                    guard let self, let presenter, navigationController?.topViewController === presenter else { return }
                    action()
                }
                if let confirm = confirmReplacement { confirm({}, perform) } else { perform() }
            },
        )
    }

    func documentViewerFailed(from viewer: UIViewController) {
        guard child === viewer, detectedFormat == .document, menuItem.isEnabled else { return }
        FilaLog.info("open \(details.path): WebKit could not display the document")
        detectedFormat = nil
        present(failurePage: ViewerFailureViewController(
            title: String(localized: "Unable to Display This Document"),
            message: String(localized: "iOS could not display this document. To see what is inside it, choose another format under Open As."),
        ))
    }

    private func canChangePermissions(after error: Error) -> Bool {
        guard let failure = error as? FilaFailure,
              failure.systemError == EACCES || failure.systemError == EPERM else { return false }
        return FileSession.shared.hello?.isPrivileged == true || details.node.ownerID == getuid()
    }

    private func showProperties() {
        guard presentedViewController == nil else { return }
        let directory = URL(fileURLWithPath: details.path).deletingLastPathComponent().path
        FileActions(presenter: self, directory: directory).showProperties(details.path)
    }

    private func reopen(as format: FileFormat) {
        guard format != detectedFormat, menuItem.isEnabled else { return }
        let replace: () -> Void = { [weak self] in self?.open(as: format) }
        if let confirmReplacement { confirmReplacement({}, replace) } else { replace() }
    }

    private func open(as format: FileFormat) {
        // Freeze editor until the reopened descriptor arrives so an atomic save's new inode is read.
        view.endEditing(true)
        view.isUserInteractionEnabled = false
        let buttons = trailingNavigationItems.map { ($0, $0.isEnabled) }
        buttons.forEach { $0.0.isEnabled = false }
        menuItem.isEnabled = false
        let (details, link) = (details, link)
        Task { [weak self] in
            defer {
                self?.view.isUserInteractionEnabled = true
                buttons.forEach { $0.0.isEnabled = $0.1 }
            }
            do {
                let file = try await DescriptorFile.open(details.path, link: link)
                try self?.present(format: format, file: file)
            } catch {
                self?.presentMessage(String(localized: "Unable to Open This File"), message: FailureMessage.text(for: error))
            }
        }
    }

    private static func name(of format: FileFormat) -> String {
        switch format {
        case .propertyList: String(localized: "Property List")
        case .machO: String(localized: "Mach-O")
        case .archive: String(localized: "Archive")
        case .image: String(localized: "Image")
        case .audio: String(localized: "Audio")
        case .video: String(localized: "Video")
        case .pdf: String(localized: "PDF")
        case .document: String(localized: "Document")
        case .sqlite: String(localized: "Database")
        case .text: String(localized: "Text")
        case .binary: String(localized: "Hex")
        }
    }
}

final class ViewerFailureViewController: TabContentViewController {
    private let status: StatusView

    init(
        title: String = String(localized: "Unable to Open This File"),
        message: String,
        button: String? = nil,
        action: (() -> Void)? = nil,
    ) {
        status = StatusView(content: .message(symbol: "exclamationmark.triangle", title: title, detail: message, button: button))
        status.action = action
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        view.addSubview(status)
        status.snp.makeConstraints { $0.edges.equalToSuperview() }
    }
}

// MARK: - Shared viewer UI helpers

extension UIBarButtonItem {
    static func viewerMenu() -> UIBarButtonItem {
        let item = UIBarButtonItem(image: UIImage(systemName: "ellipsis"), menu: UIMenu())
        item.title = String(localized: "More")
        item.accessibilityLabel = String(localized: "More")
        return item
    }

    static func viewerAction(symbol: String, label: String, action: @escaping () -> Void) -> UIBarButtonItem {
        let item = UIBarButtonItem(image: UIImage(systemName: symbol), primaryAction: UIAction { _ in action() })
        item.accessibilityLabel = label
        return item
    }
}

extension UIViewController {
    var viewerContainer: ViewerContainerViewController? { parent as? ViewerContainerViewController }

    func embedViewerChild(_ controller: UIViewController, safeAreaVertical: Bool = false) {
        addChild(controller)
        view.addSubview(controller.view)
        controller.view.snp.makeConstraints {
            $0.leading.trailing.equalToSuperview()
            if safeAreaVertical { $0.top.bottom.equalTo(view.safeAreaLayoutGuide) } else { $0.top.bottom.equalToSuperview() }
        }
        controller.didMove(toParent: self)
    }

    func showCenteredFailure(_ error: Error) {
        let label = UILabel().then {
            $0.text = FailureMessage.text(for: error)
            $0.numberOfLines = 0
            $0.textAlignment = .center
            $0.textColor = .secondaryLabel
        }
        view.addSubview(label)
        label.snp.makeConstraints {
            $0.centerY.equalToSuperview()
            $0.leading.trailing.equalTo(view.readableContentGuide)
        }
    }

    func confirmDiscardChanges(onDiscard: @escaping () -> Void) {
        let alert = AlertViewController(
            title: String.LocalizationValue("Unsaved Changes"),
            message: String.LocalizationValue("Leaving now discards your changes. The file on disk is unchanged."),
        ) { context in
            context.addAction(title: String.LocalizationValue("Cancel")) { context.dispose() }
            context.addAction(title: String.LocalizationValue("Discard"), attribute: .accent) {
                context.dispose { onDiscard() }
            }
        }
        present(alert, animated: true)
    }

    func copyContextMenu(_ value: String) -> UIContextMenuConfiguration {
        UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            UIMenu(children: [
                UIAction(title: String(localized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { _ in
                    UIPasteboard.general.string = value
                },
            ])
        }
    }
}
