import AlertController
import FilaBackendUI
import FilaFormats
import FilaProtocol
import SnapKit
import Then
import UIKit

final class HexViewerViewController: TabContentViewController {
    private var bytesPerRow = 8
    private static let pageByteCount = 64 * 1024
    private static let cachedPageCount = 32

    private let file: DescriptorFile
    private let table = UITableView(frame: .zero, style: .plain)
    private var pages: [Int64: Data] = [:]
    private var pageOrder: [Int64] = []

    init(details: FileDetails, file: DescriptorFile) {
        self.file = file
        super.init(nibName: nil, bundle: nil)
        title = URL(fileURLWithPath: details.path).lastPathComponent
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        table.do {
            $0.dataSource = self
            $0.separatorStyle = .none
            $0.rowHeight = 52
            $0.estimatedRowHeight = 0
            $0.allowsSelection = false
            $0.register(HexRowCell.self, forCellReuseIdentifier: HexRowCell.identifier)
        }
        view.addSubview(table)
        table.snp.makeConstraints {
            $0.top.bottom.equalToSuperview()
            $0.leading.trailing.equalTo(view.safeAreaLayoutGuide)
        }

        viewerContainer?.childMenuElements = [UIAction(
            title: String(localized: "Go to Offset"),
            image: UIImage(systemName: "number"),
            attributes: file.byteCount > 0 ? [] : .disabled,
        ) { [weak self] _ in self?.goToOffset() }]
        viewerContainer?.refreshBarItems()
        if file.byteCount == 0 {
            table.backgroundView = StatusView(content: .message(symbol: "doc", title: String(localized: "Empty File"), detail: nil))
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        pages.removeAll()
        pageOrder.removeAll()
        table.reloadWithAnimation()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let margin = FilaUI.horizontalListMargin(for: traitCollection, containerWidth: table.bounds.width)
        let width = max(1, table.bounds.width - 2 * margin)
        let font = HexRowCell.font
        let characterWidth = "0".size(withAttributes: [.font: font]).width
        let newWidth = width >= characterWidth * 68 ? 16 : 8
        let offsetDigits = max(8, String(max(0, file.byteCount - 1), radix: 16).count)
        let lines = ceil(CGFloat(offsetDigits) * characterWidth / width)
            + ceil(CGFloat(newWidth * 4 + 4) * characterWidth / width)
        // Fixed row height avoids per-row Auto Layout estimation on multi-gigabyte files.
        let rowHeight = ceil(lines * font.lineHeight) + 16
        guard newWidth != bytesPerRow || table.rowHeight != rowHeight else { return }
        let offset = Int64(table.indexPathsForVisibleRows?.first?.row ?? 0) * Int64(bytesPerRow)
        bytesPerRow = newWidth
        table.rowHeight = rowHeight
        table.reloadData()
        if offset < file.byteCount {
            table.scrollToRow(at: IndexPath(row: Int(offset / Int64(bytesPerRow)), section: 0), at: .top, animated: false)
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            table.reloadData()
            view.setNeedsLayout()
        }
    }

    private func bytes(forRow row: Int) -> Data {
        let offset = Int64(row) * Int64(bytesPerRow)
        let pageIndex = offset / Int64(Self.pageByteCount)
        let page = page(pageIndex)
        let start = Int(offset - pageIndex * Int64(Self.pageByteCount))
        guard start < page.count else { return Data() }
        return page.subdata(in: start ..< min(start + bytesPerRow, page.count))
    }

    private func page(_ index: Int64) -> Data {
        if let cached = pages[index] { return cached }
        let data = (try? file.read(at: index * Int64(Self.pageByteCount), count: Self.pageByteCount)) ?? Data()
        pages[index] = data
        pageOrder.append(index)
        if pageOrder.count > Self.cachedPageCount { pages.removeValue(forKey: pageOrder.removeFirst()) }
        return data
    }

    private func goToOffset() {
        let alert = AlertInputViewController(
            title: String.LocalizationValue("Go to Offset"),
            message: String.LocalizationValue("Enter a decimal offset, or a hexadecimal offset with a 0x prefix."),
            placeholder: String.LocalizationValue("Offset"),
            text: "",
            doneButtonText: String.LocalizationValue("Go"),
        ) { [weak self] text in
            guard let self else { return }
            guard let offset = HexWindow.parseOffset(text) else {
                return explain(String(localized: "That is not a valid offset. Enter a decimal offset, or a hexadecimal offset with a 0x prefix."))
            }
            guard offset < file.byteCount else {
                return explain(String(
                    format: String(localized: "This offset is past the end of the file. Enter 0x%llx or less."),
                    max(0, file.byteCount - 1),
                ))
            }
            table.scrollToRow(at: IndexPath(row: Int(offset / Int64(bytesPerRow)), section: 0), at: .top, animated: false)
        }
        present(alert, animated: true)
    }

    private func explain(_ message: String) {
        let alert = AlertViewController(title: String.LocalizationValue("Invalid Offset"), message: .init(message)) { [weak self] context in
            context.allowSimpleDispose()
            context.addAction(title: String.LocalizationValue("Close")) { context.dispose() }
            context.addAction(title: String.LocalizationValue("Go to Offset"), attribute: .accent) {
                context.dispose { self?.goToOffset() }
            }
        }
        present(alert, animated: true)
    }
}

// Deliberately non-diffable: a 4 GB file has 268M rows and cannot materialize a snapshot of row IDs.
extension HexViewerViewController: UITableViewDataSource {
    func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int {
        Int(file.byteCount / Int64(bytesPerRow) + (file.byteCount % Int64(bytesPerRow) == 0 ? 0 : 1))
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: HexRowCell.identifier, for: indexPath)
        (cell as? HexRowCell)?.show(offset: Int64(indexPath.row) * Int64(bytesPerRow), bytes: bytes(forRow: indexPath.row), width: bytesPerRow)
        return cell
    }
}

final class HexRowCell: UITableViewCell {
    static let identifier = "HexRow"
    private let line = UILabel()
    private var leadingInset: Constraint?
    private var trailingInset: Constraint?
    static var font: UIFont {
        UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: 13, weight: .regular))
    }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        line.do {
            $0.font = Self.font
            $0.adjustsFontForContentSizeCategory = true
            $0.numberOfLines = 0
            $0.lineBreakMode = .byCharWrapping
        }
        contentView.addSubview(line)
        isAccessibilityElement = true
        line.snp.makeConstraints {
            leadingInset = $0.leading.equalTo(contentView.safeAreaLayoutGuide).offset(FilaUI.Spacing.large).constraint
            trailingInset = $0.trailing.equalTo(contentView.safeAreaLayoutGuide).offset(-FilaUI.Spacing.large).constraint
            $0.top.equalToSuperview().offset(FilaUI.Spacing.small)
            $0.bottom.equalToSuperview().offset(-FilaUI.Spacing.small)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let margin = FilaUI.horizontalListMargin(for: traitCollection, containerWidth: window?.bounds.width ?? bounds.width)
        leadingInset?.update(offset: margin)
        trailingInset?.update(offset: -margin)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    func show(offset: Int64, bytes: Data, width: Int) {
        var hex = ""
        var ascii = ""
        for index in 0 ..< width {
            if index < bytes.count {
                let byte = bytes[bytes.startIndex + index]
                hex += String(format: "%02x ", byte)
                ascii.append(byte >= 0x20 && byte < 0x7F ? Character(UnicodeScalar(byte)) : ".")
            } else {
                hex += "   "
                ascii.append(" ")
            }
            if index == width / 2 - 1 { hex += " " }
        }
        line.font = Self.font
        let text = NSMutableAttributedString(string: String(format: "%08llx\n", offset), attributes: [.foregroundColor: UIColor.secondaryLabel])
        text.append(NSAttributedString(string: hex + " |" + ascii + "|", attributes: [.foregroundColor: UIColor.label]))
        line.attributedText = text
        accessibilityLabel = [String(format: "%08llx", offset), hex.trimmingCharacters(in: .whitespaces), ascii].joined(separator: ", ")
    }
}
