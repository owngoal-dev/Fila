import FilaBackendUI
import FilaFormats
import FilaProtocol
import PDFKit
import SnapKit
import Then
import UIKit

final class PDFViewerViewController: TabContentViewController {
    private let file: DescriptorFile
    private let pdfView = PDFView()
    private let pageLabel = UILabel()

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
        pdfView.do {
            $0.autoScales = true
            $0.displayMode = .singlePage
            $0.usePageViewController(true)
            $0.displayDirection = .vertical
            $0.backgroundColor = .secondarySystemBackground
        }
        pageLabel.do {
            $0.font = .preferredFont(forTextStyle: .footnote)
            $0.adjustsFontForContentSizeCategory = true
            $0.textColor = .secondaryLabel
            $0.textAlignment = .center
        }
        view.addSubview(pdfView)
        view.addSubview(pageLabel)
        pdfView.snp.makeConstraints {
            $0.leading.trailing.equalToSuperview()
            $0.top.equalTo(view.safeAreaLayoutGuide)
            $0.bottom.equalTo(pageLabel.snp.top).offset(-FilaUI.Spacing.small)
        }
        pageLabel.snp.makeConstraints {
            $0.leading.trailing.equalTo(view.layoutMarginsGuide)
            $0.bottom.equalTo(view.safeAreaLayoutGuide).offset(-FilaUI.Spacing.small)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(updatePage), name: .PDFViewPageChanged, object: pdfView)

        do {
            let data = try file.readAll(limit: PreviewLimits.fileByteCount)
            guard let document = PDFDocument(data: data) else {
                throw ViewerFailure.unsupportedContent(
                    String(localized: "Unable to open this PDF. Open it as Hex to see its contents."),
                )
            }
            guard document.pageCount <= 10000 else {
                throw ViewerFailure.unsupportedContent(String(localized: "This PDF has too many pages to preview."))
            }
            pdfView.document = document
            updatePage()
        } catch {
            pdfView.isHidden = true
            showCenteredFailure(error)
        }
    }

    @objc private func updatePage() {
        guard let document = pdfView.document, let page = pdfView.currentPage else { return }
        pageLabel.text = String(
            format: String(localized: "Page %lld of %lld"),
            Int64(document.index(for: page) + 1),
            Int64(document.pageCount),
        )
    }
}
