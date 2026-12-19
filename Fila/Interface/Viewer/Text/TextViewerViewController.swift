import AlertController
import FilaBackendUI
import FilaClient
import FilaFormats
import FilaProtocol
import RunestoneEditor
import SnapKit
import Then
import UIKit

final class TextViewerViewController: TabContentViewController {
    // Runestone lays out whole lines on the main thread; cut oversized lines and skip tree-sitter past 512 KiB.
    private static let maxLineBytes = 1024 * 1024
    private static let maxHighlightedBytes = 512 * 1024

    private let details: FileDetails
    private let file: DescriptorFile
    private let link: any LocalFileAccess

    private let textView = RunestoneEditorView.new()
    private let findBar = FindBar()
    private var pendingNotice: String?
    private var chosenLanguage: String?

    private var encoding = TextEncoding(encoding: .utf8)
    private var loadedIdentity: FileIdentity?
    private var savedText = ""
    private var isTruncated = false
    private var usesCRLF = false
    private var canEdit = false
    private var isEditingFile = false
    private var isSaving = false
    private var hasUnsavedChanges = false {
        didSet {
            isModalInPresentation = hasUnsavedChanges
            navigationController?.interactivePopGestureRecognizer?.isEnabled = !hasUnsavedChanges
            refreshBarItems()
        }
    }

    private lazy var cancelItem = UIBarButtonItem.viewerAction(symbol: "xmark", label: String(localized: "Cancel")) { [weak self] in
        self?.stopEditing()
    }
    private lazy var editItem = UIBarButtonItem.viewerAction(symbol: "pencil", label: String(localized: "Edit")) { [weak self] in
        self?.startEditing()
    }
    private lazy var saveItem = UIBarButtonItem.viewerAction(symbol: "checkmark", label: String(localized: "Save")) { [weak self] in
        self?.save()
    }

    init(details: FileDetails, file: DescriptorFile, link: any LocalFileAccess) {
        self.details = details
        self.file = file
        self.link = link
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        buildInterface()
        loadContent()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.interactivePopGestureRecognizer?.isEnabled = !hasUnsavedChanges
        (navigationController ?? parent ?? self).presentationController?.delegate = self
        refreshBarItems()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard let message = pendingNotice, presentedViewController == nil else { return }
        pendingNotice = nil
        presentMessage(title ?? details.node.name, message: message)
    }

    private func buildInterface() {
        findBar.do {
            $0.isHidden = true
            $0.onFind = { [weak self] term, forwards in self?.find(term, forwards: forwards) }
            $0.onDismiss = { [weak self] in self?.toggleFind() }
        }
        textView.do {
            $0.showTabs = false
            $0.showSpaces = false
            $0.showNonBreakingSpaces = false
            $0.showLineBreaks = false
            $0.showSoftLineBreaks = false
            $0.spellCheckingType = .no
            $0.lineSelectionDisplayType = .line
            $0.isLineWrappingEnabled = AppPreferences.shared.wrapsLines
            $0.isEditable = false
            $0.editorDelegate = self
            $0.showsHorizontalScrollIndicator = false
        }
        let stack = UIStackView(arrangedSubviews: [textView, findBar]).then { $0.axis = .vertical }
        view.addSubview(stack)
        if #available(iOS 17.0, *) { view.keyboardLayoutGuide.usesBottomSafeArea = false }
        stack.snp.makeConstraints {
            $0.top.equalToSuperview()
            $0.leading.trailing.equalTo(view.safeAreaLayoutGuide)
            $0.bottom.equalTo(view.keyboardLayoutGuide.snp.top)
        }
        if #unavailable(iOS 26.0) {
            navigationItem.scrollEdgeAppearance = UINavigationBarAppearance().then { $0.configureWithDefaultBackground() }
        }
        (navigationController ?? parent ?? self).presentationController?.delegate = self
    }

    private func loadContent() {
        do {
            try PreviewLimits.validate(byteCount: file.byteCount, format: .text)
            let bytes = try file.byteCount > PreviewLimits.textByteCount
                ? file.read(at: 0, count: Int(PreviewLimits.textByteCount))
                : file.readAll(limit: PreviewLimits.textByteCount)
            let budget = PreviewLimits.textPrefixByteCount(bytes)
            let cut = Self.longLineCut(in: bytes, upTo: budget)
            let data = Data(bytes.prefix(cut ?? budget))
            isTruncated = data.count < file.byteCount
            let decoded = TextEncoding.decode(data, allowingTruncation: isTruncated)
            encoding = decoded.encoding
            loadedIdentity = file.identity
            savedText = decoded.text
            canEdit = !isTruncated && decoded.isEditable
            apply(text: decoded.text)
            usesCRLF = canEdit && Self.isUniformlyCRLF(decoded.text)

            if cut != nil {
                pendingNotice = String(
                    format: String(localized: "Showing the first %@ of %@. A line in this file is too long to edit. Open it as Hex to see the rest."),
                    FilePresentation.byteLabel(Int64(data.count)),
                    FilePresentation.byteLabel(file.byteCount),
                )
            } else if isTruncated {
                pendingNotice = String(
                    format: String(localized: "Showing the first %@ of %@. This file is too large to edit. Open it as Hex to see the rest."),
                    FilePresentation.byteLabel(Int64(data.count)),
                    FilePresentation.byteLabel(file.byteCount),
                )
            } else if !decoded.isEditable {
                pendingNotice = String(
                    localized: "This file cannot be edited as text without changing bytes you did not edit. It is shown read-only.",
                )
            } else if encoding.encoding == .isoLatin1 {
                pendingNotice = String(
                    localized: "This file is not valid UTF-8. It is shown and saved without converting it to UTF-8.",
                )
            }
        } catch {
            pendingNotice = FailureMessage.text(for: error)
            canEdit = false
        }
        refreshBarItems()
    }

    private static func longLineCut(in data: Data, upTo count: Int) -> Int? {
        data.withUnsafeBytes { bytes in
            var lineStart = 0
            for offset in 0 ..< min(count, bytes.count) {
                let byte = bytes[offset]
                if byte == 10 || byte == 13 {
                    lineStart = offset + 1
                } else if offset - lineStart >= maxLineBytes {
                    return offset
                }
            }
            return nil
        }
    }

    private static func isUniformlyCRLF(_ text: String) -> Bool {
        var sawBreak = false
        var previous: UInt8 = 0
        for byte in text.utf8 {
            if byte == 10 {
                guard previous == 13 else { return false }
                sawBreak = true
            } else if previous == 13 {
                return false
            }
            previous = byte
        }
        return sawBreak && previous != 13
    }

    // Runestone inserts LF and normalizes pasted breaks to LF; restore CRLF on save for CRLF files.
    private static func restoringCRLF(_ text: String) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count)
        var previous: UInt8 = 0
        for byte in text.utf8 {
            if byte == 10, previous != 13 { bytes.append(13) }
            bytes.append(byte)
            previous = byte
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func apply(text: String) {
        let theme = ScaledEditorTheme.theme(for: traitCollection)
        let state = language(for: text).map { TextViewState(text: text, theme: theme, language: $0) }
            ?? TextViewState(text: text, theme: theme)
        textView.setState(state)
        textView.backgroundColor = theme.backgroundColor
    }

    private func language(for text: String) -> TreeSitterLanguage? {
        guard AppPreferences.shared.highlightsSyntax, canHighlight(text) else { return nil }
        return chosenLanguage.flatMap(TextSyntax.language(named:)) ?? TextSyntax.language(for: details.path, text: text)
    }

    private func canHighlight(_ text: String) -> Bool { text.utf8.count <= Self.maxHighlightedBytes }

    private func applyLanguageMode() {
        if let language = language(for: textView.text) {
            textView.setLanguageMode(TreeSitterLanguageMode(language: language))
        } else {
            textView.setLanguageMode(PlainTextLanguageMode())
        }
        refreshBarItems()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        guard previousTraitCollection?.userInterfaceStyle != traitCollection.userInterfaceStyle
            || previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory
        else { return }
        let theme = ScaledEditorTheme.theme(for: traitCollection)
        textView.theme = theme
        textView.backgroundColor = theme.backgroundColor
    }

    private func refreshBarItems() {
        navigationItem.title = URL(fileURLWithPath: details.path).lastPathComponent
        cancelItem.isEnabled = !isSaving
        navigationItem.hidesBackButton = isEditingFile
        navigationItem.leftBarButtonItem = isEditingFile ? cancelItem : nil
        saveItem.isEnabled = hasUnsavedChanges && !isSaving
        trailingNavigationItems = isEditingFile ? [saveItem] : (canEdit ? [editItem] : [])

        viewerContainer?.childMenuElements = menuElements()
        viewerContainer?.confirmReplacement = { [weak self] prepareToPresent, replace in
            guard let self, !isSaving else { return }
            guard hasUnsavedChanges else { leaveEditing(); return replace() }
            prepareToPresent()
            confirmDiscardChanges {
                self.apply(text: self.savedText)
                self.hasUnsavedChanges = false
                self.leaveEditing()
                replace()
            }
        }
        viewerContainer?.refreshBarItems()
    }

    private func menuElements() -> [UIMenuElement] {
        let preferences = AppPreferences.shared
        let find = UIAction(title: String(localized: "Find"), image: UIImage(systemName: "magnifyingglass")) { [weak self] _ in
            self?.toggleFind()
        }
        let wrap = UIAction(
            title: String(localized: "Wrap Lines"),
            image: UIImage(systemName: "arrow.turn.down.left"), // iOS 15-safe symbol
            state: preferences.wrapsLines ? .on : .off,
        ) { [weak self] _ in
            AppPreferences.shared.wrapsLines.toggle()
            self?.textView.isLineWrappingEnabled = AppPreferences.shared.wrapsLines
            self?.refreshBarItems()
        }
        let toggle = UIAction(
            title: String(localized: "Syntax Highlighting"),
            state: preferences.highlightsSyntax ? .on : .off,
        ) { [weak self] _ in
            AppPreferences.shared.highlightsSyntax.toggle()
            self?.applyLanguageMode()
        }
        let disabled: UIMenuElement.Attributes = canHighlight(textView.text) ? [] : .disabled
        let automatic = UIAction(
            title: String(localized: "Automatic"),
            attributes: disabled,
            state: chosenLanguage == nil ? .on : .off,
        ) { [weak self] _ in
            self?.chosenLanguage = nil
            self?.applyLanguageMode()
        }
        let languages = TextSyntax.choices.map { choice in
            UIAction(title: choice.name, attributes: disabled, state: chosenLanguage == choice.name ? .on : .off) { [weak self] _ in
                self?.chosenLanguage = choice.name
                AppPreferences.shared.highlightsSyntax = true
                self?.applyLanguageMode()
            }
        }
        let highlight = UIMenu(
            title: String(localized: "Syntax Highlighting"),
            image: UIImage(systemName: "paintbrush"),
            children: [toggle, UIMenu(title: String(localized: "Language"), options: .displayInline, children: [automatic] + languages)],
        )
        return [find, wrap, highlight]
    }

    private func startEditing() {
        guard canEdit else { return }
        isEditingFile = true
        textView.isEditable = true
        textView.becomeFirstResponder()
        refreshBarItems()
    }

    private func stopEditing() {
        guard !isSaving else { return }
        guard hasUnsavedChanges else { return leaveEditing() }
        confirmDiscardChanges { [weak self] in
            guard let self else { return }
            apply(text: savedText)
            hasUnsavedChanges = false
            leaveEditing()
        }
    }

    private func leaveEditing() {
        isEditingFile = false
        textView.isEditable = false
        textView.resignFirstResponder()
        refreshBarItems()
    }

    private func save() {
        guard canEdit, !isSaving else { return }
        let text = usesCRLF ? Self.restoringCRLF(textView.text) : textView.text
        guard let data = encoding.encode(text) else {
            return presentSaveFailure(ViewerFailure.unsupportedContent(
                String(localized: "Some characters you typed cannot be saved in this file’s encoding. Remove them and try again."),
            ))
        }
        guard data.count <= PreviewLimits.textByteCount else {
            return presentSaveFailure(ViewerFailure.tooLarge(byteCount: Int64(data.count), limit: PreviewLimits.textByteCount))
        }
        isSaving = true
        textView.isEditable = false
        refreshBarItems()
        let (path, link, loaded) = (details.path, link, loadedIdentity)
        Task { @MainActor [weak self] in
            do {
                guard let self else { return }
                switch try await AtomicSave.save(data, to: path, expecting: loaded, link: link, from: self) {
                case let .saved(written):
                    loadedIdentity = written
                    savedText = text
                    isSaving = false
                    hasUnsavedChanges = false
                    leaveEditing()
                case .kept:
                    resumeEditingAfterUnsavedSave()
                }
            } catch {
                self?.resumeEditingAfterUnsavedSave()
                self?.presentSaveFailure(error)
            }
        }
    }

    private func resumeEditingAfterUnsavedSave() {
        isSaving = false
        textView.isEditable = true
        hasUnsavedChanges = true
        refreshBarItems()
    }

    private func presentSaveFailure(_ error: Error) {
        presentMessage(String(localized: "Unable to Save"), message: FailureMessage.text(for: error, whileWriting: true))
    }

    private func toggleFind() {
        findBar.isHidden.toggle()
        if findBar.isHidden { findBar.endEditing(true) } else { findBar.becomeFirstResponderOnField() }
    }

    private func find(_ term: String, forwards: Bool) {
        guard !term.isEmpty else { return findBar.showResult(nil) }
        let text = textView.text as NSString
        let selection = textView.selectedRange
        var (first, last, target): (NSRange?, NSRange?, NSRange?) = (nil, nil, nil)
        var (count, current, position) = (0, 0, 0)
        while position < text.length {
            let match = text.range(of: term, options: [.caseInsensitive], range: NSRange(location: position, length: text.length - position))
            guard match.location != NSNotFound, match.length > 0 else { break }
            count += 1
            if first == nil { first = match }
            last = match
            if forwards ? (target == nil && match.location >= NSMaxRange(selection)) : NSMaxRange(match) <= selection.location {
                target = match
                current = count
            }
            position = NSMaxRange(match)
        }
        guard let first, let last else { return findBar.showResult(String(localized: "No results")) }
        if target == nil {
            target = forwards ? first : last
            current = forwards ? 1 : count
        }
        guard let target else { return }
        textView.selectedRange = target
        textView.scrollRangeToVisible(target)
        findBar.showResult(String(format: String(localized: "%lld of %lld"), Int64(current), Int64(count)))
    }
}

extension TextViewerViewController: UIAdaptivePresentationControllerDelegate {
    func presentationControllerDidAttemptToDismiss(_: UIPresentationController) {
        guard !isSaving else { return }
        confirmDiscardChanges { [weak self] in
            guard let self else { return }
            hasUnsavedChanges = false
            dismiss(animated: true)
        }
    }
}

extension TextViewerViewController: TextViewDelegate {
    func textViewDidChange(_: TextView) { hasUnsavedChanges = true }
}
