#if canImport(UIKit)
    import FilaBackendKit
    import FilaLog
    import UIKit

    @MainActor
    public protocol PreparableContent: AnyObject {
        func prepare(within budget: TimeInterval) async
        var isPrepared: Bool { get }
    }

    @MainActor
    open class BackendListViewController<Item: Hashable & Sendable>: TabContentViewController, PreparableContent {
        public private(set) var collectionView: UICollectionView!
        public private(set) var dataSource: UICollectionViewDiffableDataSource<Int, Item>!
        public let refresher = UIRefreshControl()

        public private(set) var items: [Item] = []
        public private(set) var visible: [Item] = []
        public private(set) var isLoading = true
        public private(set) var loadFailure: Error?
        public private(set) var isTruncated = false
        open var maximumItemCount: Int { 50000 }
        open var traceName: String { String(describing: type(of: self)) }

        open override var currentCrumbMenu: UIMenu? { crumbs.count == 1 ? BackendScreens.shell?.favoritesMenu : nil }
        open override var currentCrumbLongPressMenu: UIMenu? { crumbs.count == 1 ? BackendScreens.shell?.placesMenu : nil }

        public private(set) var loadTask: Task<Void, Never>?
        private var changesTask: Task<Void, Never>?
        private var applyRowLimit = BackendListPacing.initialRowLimit
        private var preparedLoadPending = false
        private var hasSettled = false
        private var settledWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        private var applyGeneration = 0
        private var pendingRows: [Item] = []
        private var lastApplyAt: DispatchTime?
        private var firstApplyHeldUntil: DispatchTime?
        private var reloadWasHeld = false
        private var preparationStarted = false
        private var preparationEnded = false
        private var appliedAt = DispatchTime.now()
        private var hookedAt = DispatchTime.now()

        public var holdsReloads = false {
            didSet {
                guard !holdsReloads, reloadWasHeld else { return }
                reloadWasHeld = false
                reload()
            }
        }

        public init() { super.init(nibName: nil, bundle: nil) }

        @available(*, unavailable)
        public required init?(coder _: NSCoder) { fatalError("not supported") }

        deinit {
            loadTask?.cancel()
            changesTask?.cancel()
        }

        // MARK: - Hooks

        open func makeLayout() -> UICollectionViewLayout {
            var configuration = UICollectionLayoutListConfiguration(appearance: .plain)
            configuration.backgroundColor = .clear
            return UICollectionViewCompositionalLayout.list(using: configuration)
        }

        open func makeCell(_: UICollectionView, at _: IndexPath, for _: Item) -> UICollectionViewCell {
            fatalError("makeCell(_:at:for:) must be overridden")
        }

        open func load() -> AsyncThrowingStream<[Item], Error> { AsyncThrowingStream { $0.finish() } }
        open func changes() async throws -> AsyncThrowingStream<Void, Error>? { nil }
        open func arrange(_ items: [Item]) -> [Item] { items }
        open func arranger() -> (@Sendable ([Item]) -> [Item])? { nil }
        open var statusContent: StatusView.Content? { nil }
        open func statusAction() {}
        open func refreshRequested() { reload() }
        open func willStartInitialLoad() {}
        open func loadDidFail(_: Error, hadRows _: Bool) {}
        open func loadDidComplete(received _: Int, elapsed _: TimeInterval, failed _: Bool) async {}
        open func snapshotDidApply() {}

        // MARK: - Lifecycle

        override open func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .systemBackground
            collectionView = UICollectionView(frame: .zero, collectionViewLayout: makeLayout())
            collectionView.alwaysBounceVertical = true
            collectionView.refreshControl = refresher
            refresher.addAction(UIAction { [weak self] _ in self?.refreshRequested() }, for: .valueChanged)
            view.addSubview(collectionView)
            collectionView.snp.makeConstraints { make in
                make.top.bottom.equalToSuperview()
                make.leading.trailing.equalTo(view.safeAreaLayoutGuide)
            }
            if #available(iOS 26.0, *) {
                collectionView.topEdgeEffect.style = .soft
                collectionView.bottomEdgeEffect.style = .soft
            }
            dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { [weak self] collection, indexPath, item in
                self?.makeCell(collection, at: indexPath, for: item) ?? UICollectionViewCell()
            }
            applySnapshot(animated: false)
        }

        override open func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            observeChanges()
        }

        override open func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            changesTask?.cancel()
            changesTask = nil
            loadTask?.cancel()
        }

        private func observeChanges() {
            changesTask?.cancel()
            changesTask = Task { [weak self] in
                guard let self else { return }
                let prepared = preparedLoadPending && loadTask?.isCancelled == false
                preparedLoadPending = false
                do {
                    guard let stream = try await changes() else {
                        if !prepared { reload() }
                        return
                    }
                    var first = true
                    for try await _ in stream {
                        guard !Task.isCancelled else { return }
                        if first, prepared {
                            first = false
                            await loadTask?.value
                            continue
                        }
                        first = false
                        reload()
                        await loadTask?.value
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    reload()
                }
            }
        }

        // MARK: - Loading

        public var isPrepared: Bool { hasSettled || preparationEnded }

        public func prepare(within budget: TimeInterval) async {
            loadViewIfNeeded()
            let startedAt = DispatchTime.now()
            if !preparationStarted {
                preparationStarted = true
                if loadTask == nil {
                    firstApplyHeldUntil = startedAt + budget / 2
                    startLoad()
                    preparedLoadPending = true
                }
            }
            guard !hasSettled else { return }
            await withTaskGroup(of: Void.self) { group in
                group.addTask { @MainActor [weak self] in await self?.waitUntilSettled() }
                group.addTask { try? await Task.sleep(nanoseconds: UInt64(budget * 1_000_000_000)) }
                _ = await group.next()
                group.cancelAll()
            }
            let settled = hasSettled
            guard !Task.isCancelled else { return }
            preparationEnded = true
            firstApplyHeldUntil = nil
            if !settled, lastApplyAt == nil, !pendingRows.isEmpty, loadTask != nil {
                await applyPendingRows(animated: false)
            }
            if FilaLog.isEnabled(.verbose) {
                FilaLog.verbose(
                    "list \(traceName): prepared rows=\(visible.count) pending=\(pendingRows.count)"
                        + (settled ? " in " : " budget spent at ") + "\(milliseconds(since: startedAt))ms"
                        + " window=\(viewIfLoaded?.window != nil)",
                )
            }
        }

        private func waitUntilSettled() async {
            guard !hasSettled else { return }
            let ticket = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if hasSettled || Task.isCancelled {
                        continuation.resume()
                    } else {
                        settledWaiters[ticket] = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor in self.settledWaiters.removeValue(forKey: ticket)?.resume() }
            }
        }

        private func settle() {
            hasSettled = true
            let waiters = settledWaiters
            settledWaiters = [:]
            for waiter in waiters.values { waiter.resume() }
        }

        public func reload() {
            guard viewIfLoaded?.window != nil, navigationController?.topViewController === self else { return }
            guard !holdsReloads else {
                reloadWasHeld = true
                return
            }
            firstApplyHeldUntil = nil
            startLoad()
        }

        private func startLoad() {
            let keepsContent = loadTask != nil
            loadTask?.cancel()
            loadFailure = nil
            isLoading = true
            if !keepsContent {
                willStartInitialLoad()
                applySnapshot(animated: false)
            }
            pendingRows = []
            lastApplyAt = nil
            applyRowLimit = BackendListPacing.initialRowLimit
            loadTask = Task { [weak self] in
                guard let self else { return }
                var received = 0
                var truncated = false
                var failed = false
                let startedAt = Date()
                let limit = maximumItemCount
                let traces = FilaLog.isEnabled(.verbose)
                var batches = 0
                var requestedAt = DispatchTime.now()
                do {
                    for try await batch in load() {
                        defer { requestedAt = .now() }
                        guard !Task.isCancelled else { return }
                        if traces {
                            batches += 1
                            FilaLog.verbose("list \(traceName): batch \(batches) n=\(batch.count) wait=\(milliseconds(since: requestedAt))ms")
                        }
                        let remaining = limit - received
                        pendingRows.append(contentsOf: batch.prefix(remaining))
                        received += min(remaining, batch.count)
                        if batch.count > remaining {
                            truncated = true
                            break
                        }
                        guard !keepsContent else { continue }
                        if let lastApplyAt {
                            if DispatchTime.now() < lastApplyAt + BackendListPacing.applyInterval { continue }
                        } else if let held = firstApplyHeldUntil, DispatchTime.now() < held {
                            continue
                        }
                        await applyPendingRows(animated: animatesArrival)
                        guard !Task.isCancelled else { return }
                    }
                    guard !Task.isCancelled else { return }
                    isTruncated = truncated
                    if keepsContent {
                        items = pendingRows
                        pendingRows = []
                    } else {
                        while pendingRows.count > applyRowLimit {
                            await applyPendingRows(animated: animatesArrival)
                            guard !Task.isCancelled else { return }
                        }
                        items.append(contentsOf: pendingRows)
                        pendingRows = []
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    if items.isEmpty { loadFailure = error }
                    failed = true
                    loadDidFail(error, hadRows: !items.isEmpty)
                }
                guard !Task.isCancelled else { return }
                isLoading = false
                await applyArranged(animated: keepsContent || animatesArrival, awaitingCompletion: true)
                guard !Task.isCancelled else { return }
                settle()
                refresher.endRefreshing()
                let completedAt = DispatchTime.now()
                await loadDidComplete(received: received, elapsed: Date().timeIntervalSince(startedAt), failed: failed)
                if traces {
                    FilaLog.verbose(
                        "list \(traceName): complete received=\(received) batches=\(batches) rows=\(visible.count)"
                            + " in \(Int(Date().timeIntervalSince(startedAt) * 1000))ms tail=\(milliseconds(since: completedAt))ms",
                    )
                }
            }
        }

        private func applyPendingRows(animated: Bool) async {
            let take = min(pendingRows.count, applyRowLimit)
            items.append(contentsOf: pendingRows.prefix(take))
            pendingRows.removeFirst(take)
            lastApplyAt = .now()
            let cost = await applyArranged(animated: animated)
            if let cost, viewIfLoaded?.window != nil {
                applyRowLimit = BackendListPacing.rowLimit(after: take, costing: cost)
            }
            if !visible.isEmpty { settle() }
        }

        private var animatesArrival: Bool { viewIfLoaded?.window != nil && visible.isEmpty }

        @discardableResult
        private func applyArranged(animated: Bool, awaitingCompletion: Bool = false) async -> TimeInterval? {
            guard let arranger = arranger() else {
                let startedAt = DispatchTime.now()
                if awaitingCompletion {
                    await withCheckedContinuation { continuation in
                        applySnapshot(animated: animated) { continuation.resume() }
                    }
                } else {
                    applySnapshot(animated: animated)
                }
                return max(0, Double(appliedAt.uptimeNanoseconds) - Double(startedAt.uptimeNanoseconds)) / 1_000_000_000
            }
            applyGeneration += 1
            let generation = applyGeneration
            let traces = FilaLog.isEnabled(.verbose)
            let startedAt = DispatchTime.now()
            let snapshot = items
            let arranged = await Task.detached(priority: .userInitiated) { arranger(snapshot) }.value
            guard !Task.isCancelled, generation == applyGeneration else { return nil }
            let arrangedAt = DispatchTime.now()
            if awaitingCompletion {
                await withCheckedContinuation { continuation in
                    show(arranged, animated: animated, reloadingData: false) { continuation.resume() }
                }
            } else {
                show(arranged, animated: animated, reloadingData: false, completion: nil)
            }
            if traces {
                FilaLog.verbose(
                    "list \(traceName): apply rows=\(arranged.count) of \(snapshot.count)"
                        + " arrange=\(milliseconds(since: startedAt, until: arrangedAt))ms off main "
                        + (animated ? "diff" : "apply") + "=\(milliseconds(since: arrangedAt, until: appliedAt))ms"
                        + " hooks=\(milliseconds(since: appliedAt, until: hookedAt))ms" + (animated ? " animated" : "")
                        + (awaitingCompletion ? " settled=\(milliseconds(since: hookedAt))ms" : "")
                        + (viewIfLoaded?.window == nil ? " off window" : ""),
                )
            }
            return max(0, Double(appliedAt.uptimeNanoseconds) - Double(arrangedAt.uptimeNanoseconds)) / 1_000_000_000
        }

        public func applySnapshot(animated: Bool, reloadingData: Bool = false, completion: (() -> Void)? = nil) {
            guard dataSource != nil else {
                completion?()
                return
            }
            applyGeneration += 1
            let traces = FilaLog.isEnabled(.verbose)
            let startedAt = DispatchTime.now()
            let arranged = arrange(items)
            let arrangedAt = DispatchTime.now()
            show(arranged, animated: animated, reloadingData: reloadingData, completion: completion)
            if traces {
                FilaLog.verbose(
                    "list \(traceName): apply rows=\(arranged.count) of \(items.count)"
                        + " arrange=\(milliseconds(since: startedAt, until: arrangedAt))ms "
                        + (animated && !reloadingData ? "diff" : "apply") + "=\(milliseconds(since: arrangedAt, until: appliedAt))ms"
                        + " hooks=\(milliseconds(since: appliedAt, until: hookedAt))ms"
                        + (reloadingData ? " reload" : animated ? " animated" : ""),
                )
            }
        }

        private func show(_ arranged: [Item], animated: Bool, reloadingData: Bool, completion: (() -> Void)?) {
            visible = arranged
            var snapshot = NSDiffableDataSourceSnapshot<Int, Item>()
            snapshot.appendSections([0])
            snapshot.appendItems(arranged)
            if reloadingData {
                dataSource.applySnapshotUsingReloadData(snapshot, completion: completion)
            } else {
                dataSource.apply(snapshot, animatingDifferences: animated, completion: completion)
            }
            appliedAt = .now()
            collectionView.showStatus(statusContent) { [weak self] in self?.statusAction() }
            snapshotDidApply()
            hookedAt = .now()
        }

        public func rearrange(animated: Bool) { applySnapshot(animated: animated) }
        public func redraw() { applySnapshot(animated: false, reloadingData: true) }

        public func reconfigureVisibleItems() {
            var snapshot = dataSource.snapshot()
            snapshot.reconfigureItems(snapshot.itemIdentifiers)
            // Use the synchronous main-thread overload (with completion:) to avoid iOS 16 diffable queue crash (#30).
            dataSource.apply(snapshot, animatingDifferences: false, completion: nil)
        }
    }

    enum BackendListPacing {
        static let applyInterval: TimeInterval = 0.12
        static let initialRowLimit = 4000
        static let minimumRowLimit = 1000
        static let maximumRowLimit = 20000
        static let applyTarget: TimeInterval = 0.04

        static func rowLimit(after rows: Int, costing seconds: TimeInterval) -> Int {
            guard rows > 0, seconds > 0.001 else { return maximumRowLimit }
            let scaled = Double(rows) * min(4, max(0.25, applyTarget / seconds))
            return min(maximumRowLimit, max(minimumRowLimit, Int(scaled)))
        }
    }

    private func milliseconds(since start: DispatchTime, until end: DispatchTime = .now()) -> String {
        String(format: "%.1f", max(0, Double(end.uptimeNanoseconds) - Double(start.uptimeNanoseconds)) / 1_000_000)
    }
#endif
