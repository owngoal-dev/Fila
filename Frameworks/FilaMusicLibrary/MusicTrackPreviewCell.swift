import FilaCore
import SnapKit
import Then
import UIKit

final class MusicTrackPreviewCell: UITableViewCell {
    private let artwork = MusicArtworkView()
    private let titleLabel = UILabel().then {
        $0.font = .preferredFont(forTextStyle: .title3)
        $0.adjustsFontForContentSizeCategory = true
        $0.textAlignment = .center
        $0.numberOfLines = 0
    }
    private let subtitleLabel = UILabel().then {
        $0.font = .preferredFont(forTextStyle: .subheadline)
        $0.adjustsFontForContentSizeCategory = true
        $0.textColor = .secondaryLabel
        $0.textAlignment = .center
        $0.numberOfLines = 0
    }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        artwork.layer.cornerRadius = 14
        let labels = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel]).then {
            $0.axis = .vertical
            $0.spacing = FilaUI.Spacing.compact
        }
        contentView.addSubview(artwork)
        contentView.addSubview(labels)
        artwork.snp.makeConstraints {
            $0.top.equalToSuperview().offset(FilaUI.Spacing.large)
            $0.centerX.equalToSuperview()
            $0.width.lessThanOrEqualTo(192)
            $0.width.equalTo(contentView.safeAreaLayoutGuide).offset(-FilaUI.Spacing.large * 2).priority(.high)
            $0.height.equalTo(artwork.snp.width)
        }
        labels.snp.makeConstraints {
            $0.top.equalTo(artwork.snp.bottom).offset(FilaUI.Spacing.medium)
            $0.leading.trailing.equalTo(contentView.safeAreaLayoutGuide).inset(FilaUI.Spacing.large)
            $0.bottom.equalToSuperview().inset(FilaUI.Spacing.large)
        }
        isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    override func prepareForReuse() {
        super.prepareForReuse()
        artwork.reset()
    }

    func show(_ track: MusicLibraryTrack, details: MusicLibraryEditor.Details?) {
        let title = details?.values[.title] ?? track.title
        let artist = details?.values[.artist] ?? track.artist
        let album = details?.values[.album] ?? track.album
        titleLabel.text = title.isEmpty ? String(localized: "Untitled", bundle: MusicLibraryBackend.bundle) : title
        subtitleLabel.text = [artist, album].filter { !$0.isEmpty }.joined(separator: " · ")
        artwork.show(id: track.id, pixelSize: 512)
        accessibilityLabel = [titleLabel.text, artist, album].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: ", ")
    }
}
