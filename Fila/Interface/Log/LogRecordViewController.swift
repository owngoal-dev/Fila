import FilaBackendUI
import FilaLog
import SnapKit
import Then
import UIKit

final class LogRecordViewController: UIViewController {
    private let record: FilaLog.Record

    init(record: FilaLog.Record) {
        self.record = record
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "Log Entry")
        let more = UIBarButtonItem(image: UIImage(systemName: "ellipsis"), menu: UIMenu(children: [
            UIAction(title: String(localized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { [record] _ in
                UIPasteboard.general.string = LogViewController.exportLine(record)
            },
        ]))
        more.title = String(localized: "More")
        more.accessibilityLabel = String(localized: "More")
        navigationItem.rightBarButtonItem = more
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let textView = UITextView().then {
            $0.isEditable = false
            $0.font = FilaUI.Font.monospacedBody
            $0.adjustsFontForContentSizeCategory = true
            $0.text = LogViewController.exportLine(record)
            $0.textContainerInset = FilaUI.textContainerInset
        }
        view.addSubview(textView)
        textView.snp.makeConstraints {
            $0.top.bottom.equalToSuperview()
            $0.leading.trailing.equalTo(view.safeAreaLayoutGuide)
        }
    }
}
