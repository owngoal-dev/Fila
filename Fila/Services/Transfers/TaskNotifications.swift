import FilaLog
import FilaProtocol
import Foundation
import UIKit
import UserNotifications

@MainActor
final class TaskNotifications: NSObject {
    static let shared = TaskNotifications()

    private nonisolated static let openTasksKey = "openTasks"
    private var requestedAuthorization = false

    override private init() {
        super.init()
    }

    nonisolated static func identifier(for taskID: UUID) -> String {
        "wiki.qaq.fila.task.\(taskID.uuidString)"
    }

    static func daemonNotification(for kind: OperationCenter.Kind, subtitle: String) -> JobNotification {
        JobNotification(
            completedTitle: kind.completionTitle,
            skippedTitle: String(localized: "Some Items Were Not Extracted"),
            failedTitle: String(localized: "Operation Failed"),
            subject: shortSubtitle(from: subtitle)
        )
    }

    private static func shortSubtitle(from subtitle: String) -> String {
        guard let arrow = subtitle.range(of: " → ") else { return subtitle }
        let left = String(subtitle[..<arrow.lowerBound])
        let right = String(subtitle[arrow.upperBound...])
        guard right.hasPrefix("/"), right != "/" else { return subtitle }
        let name = (right as NSString).lastPathComponent
        return name.isEmpty ? subtitle : "\(left) → \(name)"
    }

    func configure() {
        UNUserNotificationCenter.current().delegate = self
    }

    func requestAuthorizationIfNeeded() {
        guard !requestedAuthorization else { return }
        requestedAuthorization = true
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            guard settings.authorizationStatus == .notDetermined else { return }
            do {
                let granted = try await center.requestAuthorization(options: [.alert, .sound])
                FilaLog.info("notification authorization \(granted ? "granted" : "declined")")
            } catch {
                FilaLog.warning("notification authorization failed: \(error.localizedDescription)")
            }
        }
    }

    func notifyCompletion(of operation: OperationCenter.Operation) {
        guard !operation.kind.isInstant else { return }
        guard UIApplication.shared.applicationState == .background else { return }
        guard operation.succeeded || operation.failure != nil else { return }

        let content = UNMutableNotificationContent()
        let subject = operation.shortSubtitle
        if operation.succeeded {
            if operation.skippedItems > 0 {
                content.title = String(localized: "Some Items Were Not Extracted")
                content.body = String(localized: "Items not extracted: \(operation.skippedItems). Settings › Log lists each one and why.")
            } else {
                content.title = operation.kind.completionTitle
                content.body = subject
            }
        } else if let failure = operation.failure {
            content.title = FailureText.title(for: failure)
            let summary = FailureText.summary(for: failure)
            content.body = subject.isEmpty ? summary : "\(subject) — \(summary)"
        }
        content.sound = .default
        content.userInfo = [Self.openTasksKey: true]

        let request = UNNotificationRequest(
            identifier: Self.identifier(for: operation.id),
            content: content,
            trigger: nil,
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                FilaLog.warning("failed to schedule task notification: \(error.localizedDescription)")
            }
        }
    }
}

extension TaskNotifications: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter,
        willPresent _: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void,
    ) {
        Task { @MainActor in
            if UIApplication.shared.applicationState == .active {
                completionHandler([])
            } else {
                completionHandler([.banner, .list, .sound])
            }
        }
    }

    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void,
    ) {
        let shouldOpenTasks = response.notification.request.content.userInfo[Self.openTasksKey] as? Bool == true
        Task { @MainActor in
            if shouldOpenTasks {
                TransfersViewController.presentAsSheet()
            }
            completionHandler()
        }
    }
}
