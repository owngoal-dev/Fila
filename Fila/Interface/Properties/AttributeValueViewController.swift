import FilaBackendUI
import SnapKit
import Then
import UIKit

final class AttributeValueViewController: TabContentViewController {
    private let value: Data

    init(name: String, value: Data) {
        self.value = value
        super.init(nibName: nil, bundle: nil)
        title = name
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
            $0.textContainerInset = FilaUI.textContainerInset
            $0.text = String(data: value, encoding: .utf8) ?? Self.dump(value)
        }
        view.addSubview(textView)
        textView.snp.makeConstraints {
            $0.top.bottom.equalToSuperview()
            $0.leading.trailing.equalTo(view.safeAreaLayoutGuide)
        }
    }

    private static func dump(_ data: Data) -> String {
        let limit = 64 * 1024
        var lines: [String] = []
        var offset = 0
        while offset < min(data.count, limit) {
            let slice = data[data.startIndex + offset ..< data.startIndex + min(offset + 16, data.count)]
            let hex = slice.map { String(format: "%02x", $0) }.joined(separator: " ").padding(toLength: 47, withPad: " ", startingAt: 0)
            let ascii = String(slice.map { $0 >= 0x20 && $0 < 0x7F ? Character(UnicodeScalar($0)) : "." })
            lines.append(String(format: "%08x  %@ |%@|", offset, hex, ascii))
            offset += 16
        }
        if data.count > limit { lines.append("…") }
        return lines.joined(separator: "\n")
    }
}
