import Combine
import UIKit

@MainActor
enum ProgressCard {
    static func run<T: Sendable>(
        title: String,
        message: String,
        cancellable: Bool,
        from presenter: UIViewController,
        operation: @escaping @MainActor (_ update: @escaping @MainActor (String) -> Void) async throws -> T,
    ) async throws -> T {
        let subject = CurrentValueSubject<OperationCoverViewController.Source.Snapshot?, Never>(
            .init(title: title, subtitle: message, progress: nil, isCancellable: cancellable),
        )
        let work = Task { @MainActor in
            try await operation { subject.value?.subtitle = $0 }
        }
        let cover = JobCover { [weak presenter] in presenter }
        cover.show(OperationCoverViewController.Source(
            snapshot: { subject.value },
            changes: subject.map { _ in }.eraseToAnyPublisher(),
            cancel: { work.cancel() },
        ))
        let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
        // Read before settling so a late Cancel during dismissal doesn't discard a finished result.
        let cancelled = work.isCancelled
        subject.value = nil
        await cover.settled()
        if cancelled { throw CancellationError() }
        return try result.get()
    }
}
