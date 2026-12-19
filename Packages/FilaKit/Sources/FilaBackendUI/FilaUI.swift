#if canImport(UIKit)
    import Then
    import UIKit

    public enum FilaUI {
        public enum Spacing {
            public static let compact: CGFloat = 4
            public static let small: CGFloat = 8
            public static let medium: CGFloat = 12
            public static let large: CGFloat = 16
            public static let settingsTail: CGFloat = 64
        }

        public static let minimumTapTarget: CGFloat = 44
        public static let preparationBudget: TimeInterval = 0.2
        public static let selectionTintAlpha: CGFloat = 0.15
        public static let formSheetSize = CGSize(width: 555, height: 555)

        public enum IconSize {
            public static let file: CGFloat = 30
            public static let inline: CGFloat = 22
            public static let hero: CGFloat = 64
        }

        public enum Font {
            public static let monospacedBodySize: CGFloat = 15

            public static var monospacedBody: UIFont {
                UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: monospacedBodySize, weight: .regular))
            }

            public static var monospacedValue: UIFont {
                UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: 16, weight: .regular))
            }

            public static var monospacedFootnote: UIFont {
                UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .monospacedSystemFont(ofSize: 13, weight: .regular))
            }
        }

        public static var textContainerInset: UIEdgeInsets {
            UIEdgeInsets(top: Spacing.large, left: Spacing.medium, bottom: Spacing.large, right: Spacing.medium)
        }

        @MainActor
        public static func horizontalListMargin(for traitCollection: UITraitCollection, containerWidth: CGFloat) -> CGFloat {
            traitCollection.horizontalSizeClass == .regular || containerWidth >= 414 ? 20 : Spacing.large
        }
    }

    public extension UICollectionViewListCell {
        /// Horizontal inset inside `contentView.safeAreaLayoutGuide` for custom list cells.
        /// Keeps content aligned with the navigation title when iOS 27 / iPhone Duo collapses
        /// `contentView.layoutMargins` on `.plain` lists beside a split sidebar or vertical bar.
        func listContentHorizontalInset(adjacentToAccessory: Bool = false) -> CGFloat {
            if adjacentToAccessory { return FilaUI.Spacing.small }
            let defaultLeading = defaultContentConfiguration().directionalLayoutMargins.leading
            let minimum = FilaUI.horizontalListMargin(
                for: traitCollection,
                containerWidth: window?.bounds.width ?? bounds.width,
            )
            return max(defaultLeading, minimum)
        }
    }

    extension UIListContentConfiguration: @retroactive Then {}
    extension UIButton.Configuration: @retroactive Then {}
    extension UICollectionLayoutListConfiguration: @retroactive Then {}
#endif
