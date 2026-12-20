import FilaBackendKit
import FilaBackendUI
import FilaProtocol
import SnapKit
import Then
import UIKit

final class IconRowCell: UICollectionViewListCell {
    enum Density {
        case regular
        case compact
    }

    let iconView = UIImageView()

    private let linkBadge = UIImageView()
    private let appBadge = UIImageView()
    private let favoriteBadge = UIImageView()
    private let readOnlyBadge = UIImageView()

    private let nameLabel = UILabel()
    private let detailLabel = UILabel()
    private let sizeLabel = UILabel()
    private let textStack = UIStackView()
    private let rowStack = UIStackView()
    private var density: Density = .regular
    private var iconSizeConstraint: Constraint?
    private var badgeSizeConstraints: [Constraint] = []
    private var verticalInsetTop: Constraint?
    private var verticalInsetBottom: Constraint?
    private var leadingInset: Constraint?
    private var trailingInset: Constraint?
    private var hasLeadingWhenEditing = false
    private var hasTrailingWhenNotEditing = true
    private var stacksSize = false
    private var iconToken = UUID()
    private var thumbnailTask: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        build()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("not supported") }

    override func prepareForReuse() {
        super.prepareForReuse()
        thumbnailTask?.cancel()
        iconToken = UUID()
    }

    deinit { thumbnailTask?.cancel() }

    private static let regularBadgeSize: CGFloat = 12
    private static let compactBadgeSize: CGFloat = 10
    private static let compactSymbolPointSize: CGFloat = 16
    private static let compactRowSpacing: CGFloat = 10
    private static let compactPropertiesWidth: CGFloat = 36
    private static let compactPropertiesHeight: CGFloat = 32

    private func build() {
        iconView.do {
            $0.contentMode = .scaleAspectFit
            $0.tintColor = .secondaryLabel
            $0.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: FilaUI.IconSize.inline)
            $0.setContentHuggingPriority(.required, for: .horizontal)
            $0.isAccessibilityElement = false
        }
        linkBadge.image = UIImage(named: "FileIcons/alias")?.withRenderingMode(.alwaysOriginal)
        favoriteBadge.image = FilePresentation.image(for: .artwork("favorite"))
        readOnlyBadge.image = FilePresentation.image(for: .artwork("read-only"))
        appBadge.do {
            $0.backgroundColor = .systemBackground
            $0.layer.cornerRadius = 4
            $0.clipsToBounds = true
        }
        for badge in [linkBadge, appBadge, favoriteBadge, readOnlyBadge] {
            badge.contentMode = .scaleAspectFit
            badge.isAccessibilityElement = false
            iconView.addSubview(badge)
        }

        nameLabel.do {
            $0.font = .preferredFont(forTextStyle: .body)
            $0.adjustsFontForContentSizeCategory = true
            $0.lineBreakMode = .byTruncatingMiddle
            $0.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        for label in [detailLabel, sizeLabel] {
            label.font = .preferredFont(forTextStyle: .footnote)
            label.adjustsFontForContentSizeCategory = true
            label.textColor = .secondaryLabel
        }
        detailLabel.lineBreakMode = .byTruncatingMiddle
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sizeLabel.do {
            $0.textAlignment = .right
            $0.setContentCompressionResistancePriority(.required, for: .horizontal)
            $0.setContentHuggingPriority(.required, for: .horizontal)
        }

        textStack.do {
            $0.addArrangedSubview(nameLabel); $0.addArrangedSubview(detailLabel)
            $0.axis = .vertical; $0.spacing = 2; $0.alignment = .leading
        }
        rowStack.do {
            $0.addArrangedSubview(iconView); $0.addArrangedSubview(textStack); $0.addArrangedSubview(sizeLabel)
            $0.axis = .horizontal; $0.alignment = .center; $0.spacing = FilaUI.Spacing.medium
        }
        contentView.addSubview(rowStack)
        applyContentSizeCategory()

        iconView.snp.makeConstraints { iconSizeConstraint = $0.size.equalTo(FilaUI.IconSize.file).constraint }
        linkBadge.snp.makeConstraints {
            // Alias arrow sits in artwork's bottom-left; 2x scale keeps it legible on phone.
            $0.width.height.equalTo(iconView).multipliedBy(2)
            $0.leading.bottom.equalTo(iconView)
        }
        for badge in [favoriteBadge, readOnlyBadge] {
            badge.snp.makeConstraints {
                badgeSizeConstraints.append($0.size.equalTo(Self.regularBadgeSize).constraint)
                $0.leading.bottom.equalTo(iconView)
            }
        }
        appBadge.snp.makeConstraints {
            $0.width.equalTo(iconView).multipliedBy(0.55)
            $0.height.equalTo(appBadge.snp.width)
            $0.trailing.bottom.equalTo(iconView)
        }
        rowStack.snp.makeConstraints {
            leadingInset = $0.leading.equalTo(contentView.safeAreaLayoutGuide).offset(FilaUI.Spacing.large).constraint
            trailingInset = $0.trailing.equalTo(contentView.safeAreaLayoutGuide).offset(-FilaUI.Spacing.small).constraint
            verticalInsetTop = $0.top.equalToSuperview().offset(FilaUI.Spacing.small).constraint
            verticalInsetBottom = $0.bottom.equalToSuperview().offset(-FilaUI.Spacing.small).constraint
        }
        separatorLayoutGuide.snp.makeConstraints { $0.leading.equalTo(nameLabel) }
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    override func updateConfiguration(using state: UICellConfigurationState) {
        super.updateConfiguration(using: state)
        leadingInset?.update(offset: listContentHorizontalInset(adjacentToAccessory: state.isEditing && hasLeadingWhenEditing))
        trailingInset?.update(offset: -listContentHorizontalInset(adjacentToAccessory: !state.isEditing && hasTrailingWhenNotEditing))
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        applyContentSizeCategory()
    }

    private func applyContentSizeCategory() {
        let stacks = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        nameLabel.numberOfLines = stacks ? 0 : 1
        detailLabel.numberOfLines = stacks ? 0 : 1
        guard stacks != stacksSize else { return }
        stacksSize = stacks
        (stacks ? textStack : rowStack).addArrangedSubview(sizeLabel)
        sizeLabel.textAlignment = stacks ? .natural : .right
    }

    private func applyDensity(_ newDensity: Density) {
        guard density != newDensity else { return }
        density = newDensity
        let isCompact = newDensity == .compact
        iconSizeConstraint?.update(offset: isCompact ? FilaUI.IconSize.inline : FilaUI.IconSize.file)
        iconView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(
            pointSize: isCompact ? Self.compactSymbolPointSize : FilaUI.IconSize.inline
        )
        let badgeSize = isCompact ? Self.compactBadgeSize : Self.regularBadgeSize
        for constraint in badgeSizeConstraints {
            constraint.update(offset: badgeSize)
        }
        appBadge.layer.cornerRadius = isCompact ? 3 : 4
        nameLabel.font = .preferredFont(forTextStyle: isCompact ? .subheadline : .body)
        let secondaryFont = UIFont.preferredFont(forTextStyle: isCompact ? .caption2 : .footnote)
        detailLabel.font = secondaryFont
        sizeLabel.font = secondaryFont
        textStack.spacing = isCompact ? 1 : 2
        rowStack.spacing = isCompact ? Self.compactRowSpacing : FilaUI.Spacing.medium
        let verticalPadding = isCompact ? FilaUI.Spacing.compact : FilaUI.Spacing.small
        verticalInsetTop?.update(offset: verticalPadding)
        verticalInsetBottom?.update(offset: -verticalPadding)
    }

    func configure(
        name: String,
        detail: String? = nil,
        image: UIImage?,
        nameColor: UIColor = .label,
        tintColor: UIColor = .secondaryLabel,
        highlight: String? = nil,
        showsDisclosure: Bool = true,
        density: Density = .regular
    ) {
        applyDensity(density)
        nameLabel.textColor = nameColor
        let visibleName = FilePresentation.visibleName(name)
        if let highlight, !highlight.isEmpty,
           let range = name.range(of: highlight, options: [.caseInsensitive, .diacriticInsensitive])
        {
            let text = NSMutableAttributedString(string: visibleName, attributes: [.foregroundColor: nameColor])
            text.addAttribute(.foregroundColor, value: UIColor.tintColor, range: NSRange(range, in: name))
            nameLabel.attributedText = text
        } else {
            nameLabel.text = visibleName
        }
        detailLabel.text = detail
        detailLabel.isHidden = detail?.isEmpty != false
        sizeLabel.text = nil
        sizeLabel.isHidden = true
        iconView.showIcon(image)
        iconView.tintColor = tintColor
        iconView.alpha = 1
        for badge in [linkBadge, appBadge, favoriteBadge, readOnlyBadge] { badge.isHidden = true }
        thumbnailTask?.cancel()
        iconToken = UUID()
        accessories = showsDisclosure ? [.disclosureIndicator()] : []
        hasLeadingWhenEditing = false
        hasTrailingWhenNotEditing = showsDisclosure
        setNeedsUpdateConfiguration()
        accessibilityCustomActions = nil
        accessibilityLabel = [name, detail].compactMap(\.self).joined(separator: ", ")
    }

    func showProperties(action: @escaping () -> Void) {
        let title = String(localized: "Properties")
        let button = UIButton(type: .infoLight).then {
            $0.accessibilityLabel = title
            $0.addAction(UIAction { _ in action() }, for: .touchUpInside)
        }
        let container = UIView()
        container.addSubview(button)
        let reservedWidth: CGFloat
        if density == .compact {
            button.setPreferredSymbolConfiguration(UIImage.SymbolConfiguration(scale: .small), forImageIn: .normal)
            button.snp.makeConstraints {
                $0.edges.equalToSuperview()
                $0.width.equalTo(Self.compactPropertiesWidth)
                $0.height.equalTo(Self.compactPropertiesHeight)
            }
            reservedWidth = Self.compactPropertiesWidth
        } else {
            button.snp.makeConstraints {
                $0.edges.equalToSuperview()
                $0.size.equalTo(FilaUI.minimumTapTarget)
            }
            reservedWidth = FilaUI.minimumTapTarget
        }
        accessories.insert(.customView(configuration: .init(
            customView: container,
            placement: .trailing(displayed: .whenNotEditing, at: { _ in 0 }),
            reservedLayoutWidth: .custom(reservedWidth)
        )), at: 1)
        hasTrailingWhenNotEditing = true
        setNeedsUpdateConfiguration()
        accessibilityCustomActions = [UIAccessibilityCustomAction(name: title) { _ in action(); return true }]
    }

    func showFavoriteBadge() { favoriteBadge.isHidden = false }
    func showReadOnlyBadge() { readOnlyBadge.isHidden = false }

    func showApplicationIcon(_ identifier: String?, asBadge: Bool) {
        guard let artwork = SystemCapabilities.applicationArtwork else { return }
        let target = asBadge ? appBadge : iconView
        target.isHidden = false
        let token = UUID()
        iconToken = token
        if let cached = artwork.cachedIcon(for: identifier) {
            target.image = cached
            return
        }
        if asBadge { target.image = artwork.placeholder }
        Task { [weak self] in
            let image = await artwork.icon(for: identifier)
            guard let self, iconToken == token else { return }
            target.image = image
        }
    }

    func showThumbnail(for path: String, node: FileNode, session: FileSession) {
        guard FilePresentation.canHavePicture(node) else { return }
        let token = UUID()
        iconToken = token
        thumbnailTask?.cancel()
        thumbnailTask = Task { [weak self] in
            let picture = await FilePresentation.picture(for: path, node: node, session: session)
            guard let self, iconToken == token, let picture else { return }
            iconView.show(picture)
        }
    }

    func configure(_ node: FileNode, decoration: FolderDecoration? = nil, density: Density = .regular) {
        let presentation = node.kind == .directory ? decoration : nil
        let name = presentation?.name ?? node.name
        let detail = presentation.map { [$0.detail, node.name].compactMap(\.self).joined(separator: " · ") }
            ?? (node.kind == .symbolicLink ? node.link.map { "→ " + $0.target } : nil)
            ?? FilePresentation.dateLabel(node.modified)
        configure(
            name: name,
            detail: FilePresentation.visibleName(detail),
            image: FilePresentation.image(for: node),
            nameColor: presentation == nil ? .label : .systemBrown,
            density: density
        )
        detailLabel.isHidden = false
        sizeLabel.text = FilePresentation.sizeLabel(for: node)
        sizeLabel.isHidden = sizeLabel.text?.isEmpty != false
        linkBadge.isHidden = node.kind != .symbolicLink
        if let presentation {
            let isApplication = URL(fileURLWithPath: node.name).pathExtension.lowercased() == "app"
            showApplicationIcon(presentation.applicationIdentifier, asBadge: !isApplication)
        }
        iconView.alpha = node.isHidden ? 0.6 : 1
        accessories = [.multiselect(displayed: .whenEditing)]
            + (node.isNavigable ? [.disclosureIndicator(displayed: .whenNotEditing)] : [])
        hasLeadingWhenEditing = true
        hasTrailingWhenNotEditing = node.isNavigable
        setNeedsUpdateConfiguration()
        accessibilityLabel = [
            name,
            node.kind == .symbolicLink ? String(localized: "Symbolic Link") : nil,
            sizeLabel.text,
            detail,
        ].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: ", ")
    }
}
