import FilaBackendKit
import FilaBackendUI
import FilaProtocol
import SnapKit
import Then
import UIKit

final class BrowserGridCell: UICollectionViewCell {
    private let image = UIImageView()
    private let appBadge = UIImageView()
    private let label = UILabel()
    private var token = UUID()
    private var thumbnailTask: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        appBadge.do {
            $0.contentMode = .scaleAspectFit
            $0.backgroundColor = .systemBackground
            $0.layer.cornerRadius = 6
            $0.clipsToBounds = true
            $0.isAccessibilityElement = false
        }
        image.addSubview(appBadge)
        image.isAccessibilityElement = false
        label.do {
            $0.font = .preferredFont(forTextStyle: .footnote)
            $0.adjustsFontForContentSizeCategory = true
            $0.textAlignment = .center
            $0.numberOfLines = 2
            $0.lineBreakMode = .byTruncatingMiddle
        }
        contentView.addSubview(image)
        contentView.addSubview(label)
        contentView.layer.cornerRadius = 8
        contentView.clipsToBounds = true
        image.snp.makeConstraints {
            $0.top.equalToSuperview().offset(6)
            $0.centerX.equalToSuperview()
            $0.width.equalTo(64)
            $0.height.equalTo(image.snp.width)
        }
        appBadge.snp.makeConstraints {
            $0.width.equalTo(image).multipliedBy(0.55)
            $0.height.equalTo(appBadge.snp.width)
            $0.trailing.bottom.equalTo(image)
        }
        label.snp.makeConstraints {
            $0.top.equalTo(image.snp.bottom).offset(FilaUI.Spacing.compact)
            $0.leading.equalToSuperview().offset(2)
            $0.trailing.equalToSuperview().offset(-2)
        }
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError("not supported") }

    override func prepareForReuse() {
        super.prepareForReuse()
        thumbnailTask?.cancel()
        token = UUID()
    }

    deinit { thumbnailTask?.cancel() }

    override var isSelected: Bool {
        didSet {
            contentView.backgroundColor = isSelected ? .systemFill : nil
            accessibilityTraits = isSelected ? [.button, .selected] : [.button]
        }
    }

    func configure(node: FileNode, path: String, session: FileSession, decoration: FolderDecoration? = nil) {
        thumbnailTask?.cancel()
        let presentation = node.kind == .directory ? decoration : nil
        label.text = presentation.map {
            [$0.name, $0.detail].compactMap(\.self).map(FilePresentation.visibleName).joined(separator: "\n")
        } ?? FilePresentation.visibleName(node.name)
        label.textColor = presentation == nil ? .label : .systemBrown
        let isApplication = presentation != nil && URL(fileURLWithPath: node.name).pathExtension.lowercased() == "app"
        appBadge.isHidden = presentation == nil || isApplication
        accessibilityLabel = [presentation?.name, presentation?.detail, node.name].compactMap(\.self).joined(separator: ", ")
        image.showIcon(FilePresentation.image(for: node))
        image.alpha = node.isHidden ? 0.5 : 1

        let token = UUID()
        self.token = token
        if let presentation, let artwork = SystemCapabilities.applicationArtwork {
            let target = isApplication ? image : appBadge
            if let cached = artwork.cachedIcon(for: presentation.applicationIdentifier) {
                target.image = cached
            } else {
                if !isApplication { appBadge.image = artwork.placeholder }
                Task { [weak self] in
                    let icon = await artwork.icon(for: presentation.applicationIdentifier)
                    guard let self, self.token == token else { return }
                    target.image = icon
                }
            }
        }
        guard FilePresentation.canHavePicture(node) else { return }
        thumbnailTask = Task { [weak self] in
            let picture = await FilePresentation.picture(for: path, node: node, session: session)
            guard let self, self.token == token, let picture else { return }
            image.show(picture)
        }
    }
}
