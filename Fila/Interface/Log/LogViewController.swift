import FilaBackendUI
import FilaLog
import FilaProtocol
import SnapKit
import Then
import UIKit

final class LogViewController: UIViewController {
    private static let maximumRowCount = 20000
    private static let pollInterval: TimeInterval = 1
    private static let daemonPatience: UInt64 = 300_000_000

    private typealias DaemonAnswer = (records: [FilaLog.Record], dropped: UInt64)

    private let session = FileSession.shared
    private let search = UISearchController(searchResultsController: nil)
    private let droppedNotice = UIListContentView(configuration: .groupedFooter())

    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, FilaLog.Record>!
    private var records: [FilaLog.Record] = []
    private var visible: [FilaLog.Record] = []
    private var appCursor: UInt64 = 0
    private var daemonCursor: UInt64 = 0
    private var daemonDropped: UInt64 = 0
    private var sourceFilter: FilaLog.Source?
    private var searchText = ""
    private var isFollowing = true
    private var scrollsToNewestOnLayout = false
    private var timer: Timer?
    private var isFetching = false
    private var isDaemonFetchInFlight = false
    private var daemonArrival: DaemonAnswer??
    private var daemonWaiter: (token: UInt64, continuation: CheckedContinuation<Void, Never>)?
    private var daemonWaitCount: UInt64 = 0
    private var rowHeight = LogRowCell.height()

    init() {
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "Log")
        updateBarButtons()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        collectionView = UICollectionView(frame: .zero, collectionViewLayout: makeLayout()).then {
            $0.delegate = self
            $0.alwaysBounceVertical = true
            $0.contentInset.bottom = FilaUI.Spacing.settingsTail
        }
        droppedNotice.isHidden = true
        let content = UIStackView(arrangedSubviews: [collectionView, droppedNotice]).then { $0.axis = .vertical }
        view.addSubview(content)
        let cell = UICollectionView.CellRegistration<LogRowCell, FilaLog.Record> { cell, _, record in cell.show(record) }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collection, indexPath, record in
            collection.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: record)
        }
        content.snp.makeConstraints {
            $0.top.equalToSuperview()
            $0.leading.trailing.bottom.equalTo(view.safeAreaLayoutGuide)
        }

        search.searchResultsUpdater = self
        search.obscuresBackgroundDuringPresentation = false
        search.searchBar.placeholder = String(localized: "Filter")
        navigationItem.searchController = search
        navigationItem.hidesSearchBarWhenScrolling = false
        definesPresentationContext = true
        installModalDoneButton()
    }

    func loadEverything() async {
        loadViewIfNeeded()
        await poll(requireActive: false)
        scrollsToNewestOnLayout = true
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard scrollsToNewestOnLayout, collectionView.bounds.height > 0 else { return }
        scrollsToNewestOnLayout = false
        collectionView.layoutIfNeeded()
        scrollToNewest(animated: false)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            Task { await self?.refresh() }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        timer?.invalidate()
        timer = nil
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        guard traitCollection.preferredContentSizeCategory != previous?.preferredContentSizeCategory else { return }
        collectionView.setCollectionViewLayout(makeLayout(), animated: false)
    }

    private func makeLayout() -> UICollectionViewLayout {
        rowHeight = LogRowCell.height()
        let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .estimated(rowHeight))
        let group = NSCollectionLayoutGroup.vertical(layoutSize: size, subitems: [NSCollectionLayoutItem(layoutSize: size)])
        return UICollectionViewCompositionalLayout(section: NSCollectionLayoutSection(group: group))
    }

    private func refresh() async {
        guard !isFetching else { return }
        isFetching = true
        defer { isFetching = false }
        await poll(requireActive: true)
    }

    private func poll(requireActive: Bool) async {
        let answer = await daemonAnswer(within: Self.daemonPatience)
        if requireActive {
            guard !Task.isCancelled, viewIfLoaded?.window != nil, navigationController?.topViewController === self else { return }
        }
        let (appRecords, _) = FilaLog.snapshot(since: appCursor)
        if let last = appRecords.last { appCursor = last.sequence }
        if let answer {
            if let last = answer.records.last { daemonCursor = last.sequence }
            daemonDropped = answer.dropped
            updateDroppedNotice()
        }
        add(appRecords + (answer?.records ?? []))
    }

    /// Races one shared daemon fetch against a timeout so an offline daemon never stalls app log polling.
    private func daemonAnswer(within nanoseconds: UInt64) async -> DaemonAnswer? {
        if daemonArrival == nil, !isDaemonFetchInFlight {
            isDaemonFetchInFlight = true
            let session = session, cursor = daemonCursor, level = LogPreferences.level
            Task { [weak self] in
                let answer = try? await session.perform { try await $0.fetchLog(since: cursor, level: level) }
                guard let self else { return }
                isDaemonFetchInFlight = false
                daemonArrival = .some(answer)
                wakeDaemonWaiter()
            }
        }
        if daemonArrival == nil {
            daemonWaitCount &+= 1
            let token = daemonWaitCount
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                wakeDaemonWaiter()
                daemonWaiter = (token, continuation)
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: nanoseconds)
                    self?.wakeDaemonWaiter(token)
                }
            }
        }
        defer { daemonArrival = nil }
        return daemonArrival ?? nil
    }

    private func wakeDaemonWaiter(_ token: UInt64? = nil) {
        guard let waiter = daemonWaiter, token == nil || token == waiter.token else { return }
        daemonWaiter = nil
        waiter.continuation.resume()
    }

    private func add(_ incoming: [FilaLog.Record]) {
        records.append(contentsOf: incoming)
        records.sort { ($0.time, $0.source.rawValue, $0.sequence) < ($1.time, $1.source.rawValue, $1.sequence) }
        if records.count > Self.maximumRowCount { records.removeFirst(records.count - Self.maximumRowCount) }
        applyFilter()
    }

    private func applyFilter() {
        let level = LogPreferences.level, source = sourceFilter, text = searchText
        visible = records.filter {
            $0.level >= level && (source == nil || $0.source == source)
                && (text.isEmpty || $0.message.localizedCaseInsensitiveContains(text))
        }
        collectionView.showStatus(status)
        var snapshot = NSDiffableDataSourceSnapshot<Int, FilaLog.Record>()
        snapshot.appendSections([0])
        snapshot.appendItems(visible)
        dataSource.apply(snapshot, animatingDifferences: false) { [weak self] in
            guard let self, isFollowing, collectionView.bounds.height > 0 else { return }
            scrollToNewest(animated: false)
        }
    }

    private var status: StatusView.Content? {
        guard visible.isEmpty else { return nil }
        guard records.isEmpty else {
            return .message(symbol: "line.3.horizontal.decrease", title: String(localized: "No Matching Lines"), detail: String(localized: "Try different filters."))
        }
        return .message(symbol: "text.alignleft", title: String(localized: "Nothing Logged Yet"))
    }

    private func scrollToNewest(animated: Bool) {
        guard !visible.isEmpty else { return }
        collectionView.scrollToItem(at: IndexPath(item: visible.count - 1, section: 0), at: .bottom, animated: animated)
    }

    private func updateBarButtons() {
        if let item = navigationItem.rightBarButtonItem {
            item.menu = buildMenu()
        } else {
            let item = UIBarButtonItem(image: UIImage(systemName: "ellipsis"), menu: buildMenu())
            item.accessibilityLabel = String(localized: "More")
            navigationItem.rightBarButtonItem = item
        }
    }

    private func updateDroppedNotice() {
        var content = UIListContentConfiguration.groupedFooter()
        content.text = daemonDropped == 0 ? nil : String(format: String(localized: "%lld earlier lines from filad were discarded."), Int64(daemonDropped))
        droppedNotice.configuration = content
        droppedNotice.isHidden = daemonDropped == 0
    }

    private func buildMenu() -> UIMenu {
        let levels = UIMenu(
            title: String(localized: "Level"),
            image: UIImage(systemName: "line.3.horizontal.decrease"),
            children: FilaLog.Level.allCases.reversed().map { level in
                UIAction(title: Self.title(for: level), state: LogPreferences.level == level ? .on : .off) { [weak self] _ in
                    LogPreferences.level = level
                    FilaLog.minimumLevel = level
                    FilaLog.log(level, "log level is now \(level.tag)")
                    self?.updateBarButtons()
                    self?.applyFilter()
                }
            },
        )
        let sources = UIMenu(
            title: String(localized: "Process"),
            image: UIImage(systemName: "app.connected.to.app.below.fill"),
            children: [nil, FilaLog.Source.app, FilaLog.Source.daemon].map { source in
                UIAction(title: source?.name ?? String(localized: "Both"), state: sourceFilter == source ? .on : .off) { [weak self] _ in
                    self?.sourceFilter = source
                    self?.updateBarButtons()
                    self?.applyFilter()
                }
            },
        )
        let actions = FilaMenu.groups([
            UIAction(title: String(localized: "Jump to Latest"), image: UIImage(systemName: "arrow.down.to.line")) { [weak self] _ in
                self?.isFollowing = true
                self?.scrollToNewest(animated: true)
            },
            UIAction(title: String(localized: "Share"), image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in self?.share() },
        ], [
            UIAction(title: String(localized: "Clear"), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in self?.clear() },
        ])
        return UIMenu(children: FilaMenu.groups([levels, sources]) + actions)
    }

    private func share() {
        let text = visible.map(Self.exportLine).joined(separator: "\n")
        Task { [weak self] in
            do {
                let directory = try await FileSession.shared.makeTemporaryDirectory()
                var handedOff = false
                defer { if !handedOff { try? FileManager.default.removeItem(at: directory) } }
                guard let self, viewIfLoaded?.window != nil,
                      navigationController?.topViewController === self,
                      presentedViewController == nil else { return }
                let url = directory.appendingPathComponent("fila.log")
                try text.write(to: url, atomically: false, encoding: .utf8)
                let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                controller.completionWithItemsHandler = { _, _, _, _ in try? FileManager.default.removeItem(at: directory) }
                anchor(controller, to: collectionView)
                present(controller, animated: true)
                handedOff = true
            } catch { FilaLog.error("Log export failed: \(error)") }
        }
    }

    private func clear() {
        FilaLog.clear()
        appCursor = FilaLog.snapshot().records.last?.sequence ?? appCursor
        records = []
        daemonDropped = 0
        isFollowing = true
        updateDroppedNotice()
        applyFilter()
    }

    private static func title(for level: FilaLog.Level) -> String {
        switch level {
        case .verbose: String(localized: "Verbose")
        case .info: String(localized: "Info")
        case .warning: String(localized: "Warning")
        case .error: String(localized: "Error")
        }
    }

    static func exportLine(_ record: FilaLog.Record) -> String {
        "\(timeText(record.time)) \(record.level.tag) \(record.source.name) \(record.message)"
    }

    /// `HH:mm:ss.SSS` via localtime_r (DateFormatter is too slow per visible row).
    static func timeText(_ time: Double) -> String {
        var seconds = time_t(time), parts = tm()
        localtime_r(&seconds, &parts)
        let ms = Int((time - time.rounded(.down)) * 1000)
        return String(format: "%02d:%02d:%02d.%03d", parts.tm_hour, parts.tm_min, parts.tm_sec, ms)
    }
}

extension LogViewController: UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let record = dataSource.itemIdentifier(for: indexPath) else { return }
        navigationController?.pushViewController(LogRecordViewController(record: record), animated: true)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView.isDragging || scrollView.isDecelerating else { return }
        let distance = scrollView.contentSize.height + scrollView.adjustedContentInset.bottom
            - scrollView.bounds.height - scrollView.contentOffset.y
        isFollowing = distance <= rowHeight
    }

    func collectionView(_: UICollectionView, contextMenuConfigurationForItemAt indexPath: IndexPath, point _: CGPoint) -> UIContextMenuConfiguration? {
        guard let record = dataSource.itemIdentifier(for: indexPath) else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            UIMenu(children: [
                UIAction(title: String(localized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { _ in
                    UIPasteboard.general.string = LogViewController.exportLine(record)
                },
            ])
        }
    }
}

extension LogViewController: UISearchResultsUpdating {
    func updateSearchResults(for searchController: UISearchController) {
        let text = searchController.searchBar.text ?? ""
        guard text != searchText else { return }
        searchText = text
        applyFilter()
    }
}

enum LogPreferences {
    private static let key = "wiki.qaq.fila.log.level"

    static var level: FilaLog.Level {
        get {
            guard let stored = UserDefaults.standard.object(forKey: key) as? Int,
                  let level = FilaLog.Level(rawValue: UInt8(truncatingIfNeeded: stored)) else { return .info }
            return level
        }
        set { UserDefaults.standard.set(Int(newValue.rawValue), forKey: key) }
    }
}
