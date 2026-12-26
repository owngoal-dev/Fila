import UIKit

@MainActor
enum CardQuestion {
    private static var key = 0

    static func ask<Value: Sendable>(
        whenGone: Value,
        from presenter: UIViewController,
        _ build: (_ reply: @escaping (Value) -> Void) -> UIAlertController,
    ) async -> Value {
        await withCheckedContinuation { continuation in
            let answer = Answer(continuation, whenGone: whenGone)
            let alert = build { [weak answer] value in
                answer?.resume(value)
            }
            objc_setAssociatedObject(alert, &key, answer, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            presenter.present(alert, animated: true)
        }
    }

    private final class Answer<Value: Sendable> {
        private var continuation: CheckedContinuation<Value, Never>?
        private let whenGone: Value

        init(_ continuation: CheckedContinuation<Value, Never>, whenGone: Value) {
            self.continuation = continuation
            self.whenGone = whenGone
        }

        func resume(_ value: Value) {
            continuation?.resume(returning: value)
            continuation = nil
        }

        deinit { continuation?.resume(returning: whenGone) }
    }
}
