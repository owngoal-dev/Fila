import FilaCore
import SnapKit
import Then
import UIKit

final class MusicTrackCell: UICollectionViewListCell {
    private var track: MusicLibraryTrack?
    private let coverView = MusicArtworkView()
    private var leadingInset: Constraint?
    private var trailingInset: Constraint?
    private let titleLabel = UILabel().then {
        $0.font = .preferredFont(forTextStyle: .headline)
        $0.adjustsFontForContentSizeCategory = true
        $0.lineBreakMode = .byTruncatingTail
    }
    private let subtitleLabel = UILabel().then {
        $0.font = .preferredFont(forTextStyle: .footnote)
        $0.textColor = .secondaryLabel
        $0.adjustsFontForContentSizeCategory = true
        $0.lineBreakMode = .byTruncatingTail
    }
    private let durationLabel = UILabel().then {
        $0.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .monospacedDigitSystemFont(ofSize: 13, weight: .regular))
        $0.textColor = .secondaryLabel
        $0.textAlignment = .right
        $0.adjustsFontForContentSizeCategory = true
        $0.setContentCompressionResistancePriority(.required, for: .horizontal)
        $0.setContentHuggingPriority(.required, for: .horizontal)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        let names = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel]).then {
            $0.axis = .vertical
            $0.spacing = 3
            $0.setContentHuggingPriority(.defaultLow, for: .horizontal)
        }
        let row = UIStackView(arrangedSubviews: [coverView, names, durationLabel]).then {
            $0.axis = .horizontal
            $0.alignment = .center
            $0.spacing = FilaUI.Spacing.medium
        }
        contentView.addSubview(row)
        row.snp.makeConstraints {
            leadingInset = $0.leading.equalTo(contentView.safeAreaLayoutGuide).offset(FilaUI.Spacing.large).constraint
            trailingInset = $0.trailing.equalTo(contentView.safeAreaLayoutGuide).offset(-FilaUI.Spacing.small).constraint
            $0.top.bottom.equalToSuperview().inset(FilaUI.Spacing.small)
        }
        coverView.snp.makeConstraints { $0.size.equalTo(FilaUI.minimumTapTarget) }
        separatorLayoutGuide.snp.makeConstraints { $0.leading.equalTo(titleLabel) }
        accessories = [.disclosureIndicator()]
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    override func updateConfiguration(using state: UICellConfigurationState) {
        super.updateConfiguration(using: state)
        leadingInset?.update(offset: listContentHorizontalInset())
        trailingInset?.update(offset: -listContentHorizontalInset(adjacentToAccessory: true))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    override func prepareForReuse() {
        super.prepareForReuse()
        coverView.reset()
        track = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateSubtitle()
    }

    func show(_ track: MusicLibraryTrack) {
        self.track = track
        titleLabel.text = track.title.isEmpty ? String(localized: "Untitled", bundle: MusicLibraryBackend.bundle) : track.title
        durationLabel.text = Self.durationText(track.duration)
        updateSubtitle()
        coverView.show(id: track.id, pixelSize: 120)
        accessibilityLabel = [titleLabel.text, track.artist, track.album, durationLabel.text]
            .compactMap(\.self).filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private func updateSubtitle() {
        guard let track else { return }
        let parts = bounds.width < 600 ? [track.artist] : [track.artist, track.album]
        let text = parts.filter { !$0.isEmpty }.joined(separator: " · ")
        if subtitleLabel.text != text { subtitleLabel.text = text }
        subtitleLabel.isHidden = text.isEmpty
    }

    private static func durationText(_ duration: TimeInterval) -> String {
        guard duration.isFinite, duration >= 0, duration < Double(Int.max) else { return "—" }
        let s = Int64(duration)
        return s >= 3600
            ? String(format: "%lld:%02lld:%02lld", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%lld:%02lld", s / 60, s % 60)
    }
}
