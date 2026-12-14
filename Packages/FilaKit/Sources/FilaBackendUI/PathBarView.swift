#if canImport(UIKit)
    import SnapKit
    import Then
    import UIKit

    // Delays button touch-down until lift so tap opens primary menu while a held finger opens long-press menu.
    private final class HeldTouch: UIGestureRecognizer {
        private weak var touch: UITouch?
        private var lifted = true

        var isHeld: Bool {
            guard !lifted, let touch else { return false }
            return touch.phase == .began || touch.phase == .moved || touch.phase == .stationary
        }

        override func touchesBegan(_ touches: Set<UITouch>, with _: UIEvent) {
            touch = touches.first
            lifted = false
        }

        override func touchesMoved(_: Set<UITouch>, with _: UIEvent) {}
        override func touchesEnded(_: Set<UITouch>, with _: UIEvent) { lifted = true; state = .failed }
        override func touchesCancelled(_: Set<UITouch>, with _: UIEvent) { state = .failed }
    }

    private final class CurrentCrumbButton: UIButton {
        var longPressMenu: UIMenu?
        weak var heldTouch: HeldTouch?

        override func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            configurationForMenuAtLocation location: CGPoint,
        ) -> UIContextMenuConfiguration? {
            guard heldTouch?.isHeld == true, let longPressMenu else {
                return super.contextMenuInteraction(interaction, configurationForMenuAtLocation: location)
            }
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in longPressMenu }
        }
    }

    public final class PathBarView: UIScrollView {
        public struct Crumb: Equatable {
            public let title: String
            public let target: String
            public let icon: UIImage?

            public init(title: String, target: String = "", icon: UIImage? = nil) {
                self.title = title
                self.target = target
                self.icon = icon
            }
        }

        public var onSelect: ((Crumb) -> Void)?
        var currentMenu: UIMenu? { didSet { currentButton.menu = currentMenu } }
        var currentLongPressMenu: UIMenu? { didSet { currentButton.longPressMenu = currentLongPressMenu } }

        private let text = UITextView()
        private let currentButton = CurrentCrumbButton(type: .custom)
        private var textWidth: Constraint?
        private var revealsCurrentComponent = true
        private var lastViewportWidth: CGFloat = 0
        private let marker = UIView()
        private var currentRange = NSRange(location: 0, length: 0)
        private var currentTapRange = NSRange(location: 0, length: 0)
        private var shown: [Crumb] = []
        private static let markerHeight: CGFloat = 3
        private static let markerAlpha: CGFloat = 0.2
        private static let component = NSAttributedString.Key("wiki.qaq.fila.pathComponent")
        private static var font: UIFont { .preferredFont(forTextStyle: .subheadline) }
        private static var currentFont: UIFont { .systemFont(ofSize: font.pointSize, weight: .semibold) }

        override public init(frame: CGRect) {
            super.init(frame: frame)
            showsHorizontalScrollIndicator = false
            contentInsetAdjustmentBehavior = .never
            marker.do {
                $0.backgroundColor = tintColor.withAlphaComponent(Self.markerAlpha)
                $0.layer.cornerRadius = Self.markerHeight / 2
                $0.isUserInteractionEnabled = false
            }
            addSubview(marker)
            text.do {
                $0.isEditable = false
                $0.isSelectable = false
                $0.isScrollEnabled = false
                $0.backgroundColor = .clear
                $0.textContainerInset = .zero
                $0.textContainer.lineFragmentPadding = 0
                $0.textContainer.maximumNumberOfLines = 1
                $0.textContainer.lineBreakMode = .byClipping
                $0.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
            }
            addSubview(text)
            currentButton.do {
                $0.showsMenuAsPrimaryAction = true
                $0.backgroundColor = .clear
                $0.isHidden = true
            }
            let held = HeldTouch(target: nil, action: nil).then {
                $0.delaysTouchesBegan = true
                $0.cancelsTouchesInView = false
            }
            currentButton.addGestureRecognizer(held)
            currentButton.heldTouch = held
            addSubview(currentButton)
            text.snp.makeConstraints { make in
                make.leading.equalTo(contentLayoutGuide).offset(FilaUI.Spacing.large)
                make.trailing.equalTo(contentLayoutGuide).offset(-FilaUI.Spacing.large)
                make.top.bottom.equalTo(contentLayoutGuide)
                make.height.equalTo(frameLayoutGuide)
                textWidth = make.width.equalTo(0).constraint
            }
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) { fatalError("not supported") }

        public func setCrumbs(_ crumbs: [Crumb]) {
            let shouldReveal = shown.map(\.target) != crumbs.map(\.target) || revealsCurrentComponent
                || abs(contentOffset.x - revealedOffset) < 1
            shown = crumbs
            let line = NSMutableAttributedString()
            var actions: [UIAccessibilityCustomAction] = []
            currentRange = NSRange(location: 0, length: 0)
            currentTapRange = currentRange
            for (index, crumb) in crumbs.enumerated() {
                let isCurrent = index == crumbs.count - 1
                let componentStart = line.length
                if let image = crumb.icon, image.size.width > 0, image.size.height > 0 {
                    let attachment = NSTextAttachment(image: image)
                    let side = Self.font.lineHeight
                    let scale = min(side / image.size.width, side / image.size.height)
                    let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                    attachment.bounds = CGRect(x: 0, y: Self.font.descender + (side - size.height) / 2, width: size.width, height: size.height)
                    let token = NSMutableAttributedString(attachment: attachment)
                    token.append(NSAttributedString(string: " ", attributes: [.font: Self.font]))
                    token.addAttribute(Self.component, value: index, range: NSRange(location: 0, length: token.length))
                    line.append(token)
                }
                if isCurrent { currentRange = NSRange(location: line.length, length: (crumb.title as NSString).length) }
                line.append(NSAttributedString(string: crumb.title, attributes: [
                    .font: isCurrent ? Self.currentFont : Self.font,
                    .foregroundColor: isCurrent ? UIColor.label : UIColor.secondaryLabel,
                    Self.component: index,
                ]))
                if isCurrent {
                    currentTapRange = NSRange(location: componentStart, length: line.length - componentStart)
                    break
                }
                let separator = NSMutableAttributedString(attributedString: Self.separator)
                separator.addAttribute(Self.component, value: index, range: NSRange(location: 0, length: separator.length))
                line.append(separator)
                actions.append(UIAccessibilityCustomAction(name: crumb.title) { [weak self] _ in
                    self?.onSelect?(crumb)
                    return true
                })
            }
            text.attributedText = line
            text.accessibilityLabel = crumbs.map(\.title).joined(separator: " › ")
            text.accessibilityCustomActions = actions
            currentButton.accessibilityLabel = crumbs.last?.title
            currentButton.isHidden = currentMenu == nil || crumbs.isEmpty
            textWidth?.update(offset: ceil(text.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)).width))
            if shouldReveal { revealCurrentComponent() }
        }

        public func revealCurrentComponent() {
            revealsCurrentComponent = true
            setNeedsLayout()
        }

        override public func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { revealCurrentComponent() }
        }

        private static var separator: NSAttributedString {
            let chevron = UIImage(systemName: "chevron.right", withConfiguration: UIImage.SymbolConfiguration(font: font, scale: .small))?
                .withTintColor(.tertiaryLabel, renderingMode: .alwaysOriginal)
            let line = NSMutableAttributedString(string: "  ", attributes: [.font: font])
            if let chevron { line.append(NSAttributedString(attachment: NSTextAttachment(image: chevron))) }
            line.append(NSAttributedString(string: "  ", attributes: [.font: font]))
            return line
        }

        @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
            guard let position = text.closestPosition(to: recognizer.location(in: text)) else { return }
            let storage = text.textStorage
            let offset = min(text.offset(from: text.beginningOfDocument, to: position), storage.length - 1)
            guard offset >= 0, let index = storage.attribute(Self.component, at: offset, effectiveRange: nil) as? Int,
                  index < shown.count - 1 else { return }
            onSelect?(shown[index])
        }

        private func glyphRect(for range: NSRange) -> CGRect? {
            guard let start = text.position(from: text.beginningOfDocument, offset: range.location),
                  let end = text.position(from: start, offset: range.length),
                  let textRange = text.textRange(from: start, to: end) else { return nil }
            return text.convert(text.firstRect(for: textRange), to: self)
        }

        override public func layoutSubviews() {
            super.layoutSubviews()
            let inset = max(0, (bounds.height - Self.font.lineHeight) / 2)
            if abs(text.textContainerInset.top - inset) > 0.5 {
                text.textContainerInset = UIEdgeInsets(top: inset, left: 0, bottom: inset, right: 0)
                text.layoutIfNeeded()
            }
            marker.backgroundColor = tintColor.withAlphaComponent(Self.markerAlpha)
            if let glyphs = glyphRect(for: currentRange) {
                marker.frame = CGRect(x: glyphs.minX, y: glyphs.maxY - Self.font.descender.magnitude - Self.markerHeight, width: glyphs.width, height: Self.markerHeight)
            }
            marker.isHidden = marker.frame.isEmpty || marker.frame.isInfinite
            if currentMenu != nil, let glyphs = glyphRect(for: currentTapRange) {
                currentButton.frame = CGRect(x: glyphs.minX, y: 0, width: glyphs.width + FilaUI.Spacing.large, height: bounds.height)
                currentButton.isHidden = glyphs.isEmpty || glyphs.isInfinite
            } else {
                currentButton.isHidden = true
            }
            if abs(bounds.width - lastViewportWidth) > 0.5 {
                lastViewportWidth = bounds.width
                revealsCurrentComponent = true
            }
            if isTracking || isDragging || isDecelerating {
                revealsCurrentComponent = false
                return
            }
            guard revealsCurrentComponent, window != nil, bounds.width > 0, contentSize.width > 0 else { return }
            revealsCurrentComponent = false
            setContentOffset(CGPoint(x: revealedOffset, y: 0), animated: false)
        }

        private var revealedOffset: CGFloat {
            let end = max(0, contentSize.width - bounds.width)
            let separator = currentTapRange.location - 5 // "  " + chevron + "  "
            guard separator >= 0, let glyph = glyphRect(for: NSRange(location: separator, length: 1)),
                  !glyph.isEmpty, !glyph.isInfinite else { return end }
            return min(end, max(0, glyph.minX))
        }

        override public func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
            super.traitCollectionDidChange(previousTraitCollection)
            guard previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory,
                  !shown.isEmpty else { return }
            setCrumbs(shown)
        }
    }
#endif
