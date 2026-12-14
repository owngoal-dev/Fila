import UIKit

@MainActor
final class JobCover {
    private let presenter: () -> UIViewController?
    private var isShowing = false
    private var pending: (() -> Void)?

    init(presenter: @escaping () -> UIViewController?) { self.presenter = presenter }

    func show(_ source: OperationCoverViewController.Source) {
        guard let presenter = presenter() else { return }
        OperationCoverViewController.present(
            source,
            from: presenter,
            // Strong capture keeps `JobCover` alive until dismissal runs `pending`.
            shown: { [self] in isShowing = true },
            dismissed: { [self] in
                isShowing = false
                let waiting = pending
                pending = nil
                waiting?()
            },
        )
    }

    func show(job identifier: UInt64, in center: OperationCenter) {
        if let operation = center.operation(forJob: identifier) { show(.operation(operation.id, in: center)) }
    }

    func settle(_ complete: @escaping () -> Void) {
        guard isShowing else { return complete() }
        pending = complete
    }

    func settled() async {
        await withCheckedContinuation { continuation in settle { continuation.resume() } }
    }
}
