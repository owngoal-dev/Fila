import Darwin
import Dispatch
import FilaLog
import FilaProtocol
import Foundation

/// Lazily loads `UserNotifications.framework` and posts completion banners on
/// behalf of `wiki.qaq.fila` when a persistent daemon job finishes with no
/// foreground app peer connected.
///
/// Uses ObjC runtime dynamic invocation instead of `import UserNotifications`
/// so `filad` keeps its strict link/import budget and incurs zero framework
/// memory overhead during normal foreground use.
enum DaemonNotificationPoster {
    private static let bundleIdentifier = "wiki.qaq.fila"
    private static let frameworkPath = "/System/Library/Frameworks/UserNotifications.framework/UserNotifications"
    private static let openTasksKey = "openTasks"
    private static let queue = DispatchQueue(
        label: "wiki.qaq.fila.daemon.notifications",
        qos: .utility,
        autoreleaseFrequency: .workItem
    )

    private static let frameworkLoaded: Bool = dlopen(frameworkPath, RTLD_LAZY) != nil

    static func identifier(for taskID: UUID) -> String {
        "wiki.qaq.fila.task.\(taskID.uuidString)"
    }

    static func post(
        taskID: UUID,
        notification: JobNotification,
        outcome: FilaFailure,
        skipped: Int64,
        completion: @escaping @Sendable () -> Void
    ) {
        let once = Once(completion)
        queue.async {
            autoreleasepool {
                postOnQueue(
                    taskID: taskID,
                    notification: notification,
                    outcome: outcome,
                    skipped: skipped,
                    once: once
                )
            }
        }
    }

    private static func postOnQueue(
        taskID: UUID,
        notification: JobNotification,
        outcome: FilaFailure,
        skipped: Int64,
        once: Once
    ) {
        guard frameworkLoaded else {
            FilaLog.warning("background notification skipped: UserNotifications.framework failed to load")
            once.fire()
            return
        }

        guard let center = makeNotificationCenter() else {
            FilaLog.warning("background notification skipped: UNUserNotificationCenter unavailable")
            once.fire()
            return
        }

        let (title, body) = composeText(notification: notification, outcome: outcome, skipped: skipped)
        guard let content = makeContent(title: title, body: body),
              let request = makeRequest(identifier: identifier(for: taskID), content: content)
        else {
            FilaLog.warning("background notification skipped: failed to construct UNNotificationRequest")
            once.fire()
            return
        }

        let addSelector = NSSelectorFromString("addNotificationRequest:withCompletionHandler:")
        guard let centerObject = center as? NSObject,
              centerObject.responds(to: addSelector),
              let centerClass: AnyClass = object_getClass(centerObject),
              let addMethod = class_getInstanceMethod(centerClass, addSelector)
        else {
            FilaLog.warning("background notification skipped: addNotificationRequest:withCompletionHandler: unavailable")
            once.fire()
            return
        }

        // `@escaping` is mandatory on the ObjC block parameter: `UNUserNotificationCenter`
        // copies the completion block asynchronously, and a non-escaping `@convention(block)`
        // trips `_swift_isEscapingClosureAtFileLocation` (SIGTRAP) as soon as `addRequest` returns.
        typealias AddRequestIMP = @convention(c) (AnyObject, Selector, AnyObject, @escaping @convention(block) (NSError?) -> Void) -> Void
        let addRequest = unsafeBitCast(method_getImplementation(addMethod), to: AddRequestIMP.self)

        // Retain `center` until `usernoted` invokes the completion callback, and guard against
        // a stalled reply ever holding `filad` alive past idle exit.
        let retainedCenter = center
        let taskIdentifier = taskID.uuidString
        queue.asyncAfter(deadline: .now() + .seconds(10)) {
            if once.fire() {
                FilaLog.warning("background notification timed out for task \(taskIdentifier)")
            }
        }
        let completionBlock: @convention(block) (NSError?) -> Void = { error in
            _ = retainedCenter
            if let error {
                FilaLog.warning("background notification failed for task \(taskIdentifier): \(error.localizedDescription)")
            } else {
                FilaLog.info("background notification posted for task \(taskIdentifier)")
            }
            once.fire()
        }
        addRequest(centerObject, addSelector, request, completionBlock)
    }

    private static func composeText(
        notification: JobNotification,
        outcome: FilaFailure,
        skipped: Int64
    ) -> (title: String, body: String) {
        if outcome.code == .success {
            if skipped > 0 {
                let body = notification.subject.isEmpty
                    ? "\(skipped)"
                    : "\(notification.subject) (\(skipped))"
                return (notification.skippedTitle, body)
            }
            return (notification.completedTitle, notification.subject)
        }
        return (notification.failedTitle, notification.subject)
    }

    private static func makeNotificationCenter() -> AnyObject? {
        guard let centerClass = NSClassFromString("UNUserNotificationCenter") else { return nil }
        let allocSelector = NSSelectorFromString("alloc")
        let initSelector = NSSelectorFromString("initWithBundleIdentifier:")
        guard let allocMethod = class_getClassMethod(centerClass, allocSelector),
              let initMethod = class_getInstanceMethod(centerClass, initSelector)
        else { return nil }

        typealias AllocIMP = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
        typealias InitIMP = @convention(c) (UnsafeMutableRawPointer, Selector, NSString) -> Unmanaged<AnyObject>?

        let alloc = unsafeBitCast(method_getImplementation(allocMethod), to: AllocIMP.self)
        let initWithBundleID = unsafeBitCast(method_getImplementation(initMethod), to: InitIMP.self)

        guard let allocated = alloc(centerClass, allocSelector) else { return nil }
        guard let initialized = initWithBundleID(allocated.toOpaque(), initSelector, bundleIdentifier as NSString) else {
            return nil
        }
        return initialized.takeRetainedValue()
    }

    private static func makeContent(title: String, body: String) -> AnyObject? {
        guard let contentClass = NSClassFromString("UNMutableNotificationContent") else { return nil }
        let newSelector = NSSelectorFromString("new")
        guard let newMethod = class_getClassMethod(contentClass, newSelector) else { return nil }

        typealias NewIMP = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
        let create = unsafeBitCast(method_getImplementation(newMethod), to: NewIMP.self)
        guard let content = create(contentClass, newSelector)?.takeRetainedValue() else { return nil }

        setObjectProperty(on: content, selectorName: "setTitle:", value: title as NSString)
        setObjectProperty(on: content, selectorName: "setBody:", value: body as NSString)
        setObjectProperty(on: content, selectorName: "setUserInfo:", value: [openTasksKey: true] as NSDictionary)
        if let sound = defaultSound() {
            setObjectProperty(on: content, selectorName: "setSound:", value: sound)
        }
        return content
    }

    private static func defaultSound() -> AnyObject? {
        guard let soundClass = NSClassFromString("UNNotificationSound") else { return nil }
        let selector = NSSelectorFromString("defaultSound")
        guard let method = class_getClassMethod(soundClass, selector) else { return nil }

        typealias SoundIMP = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
        let getDefaultSound = unsafeBitCast(method_getImplementation(method), to: SoundIMP.self)
        return getDefaultSound(soundClass, selector)?.takeUnretainedValue()
    }

    private static func makeRequest(identifier: String, content: AnyObject) -> AnyObject? {
        guard let requestClass = NSClassFromString("UNNotificationRequest") else { return nil }
        let selector = NSSelectorFromString("requestWithIdentifier:content:trigger:")
        guard let method = class_getClassMethod(requestClass, selector) else { return nil }

        typealias RequestIMP = @convention(c) (AnyClass, Selector, NSString, AnyObject, AnyObject?) -> Unmanaged<AnyObject>?
        let create = unsafeBitCast(method_getImplementation(method), to: RequestIMP.self)
        return create(requestClass, selector, identifier as NSString, content, nil)?.takeUnretainedValue()
    }

    private static func setObjectProperty(on object: AnyObject, selectorName: String, value: AnyObject?) {
        let selector = NSSelectorFromString(selectorName)
        guard let nsObject = object as? NSObject,
              nsObject.responds(to: selector),
              let cls: AnyClass = object_getClass(nsObject),
              let method = class_getInstanceMethod(cls, selector)
        else { return }

        typealias SetterIMP = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
        let setter = unsafeBitCast(method_getImplementation(method), to: SetterIMP.self)
        setter(nsObject, selector, value)
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: (@Sendable () -> Void)?

        init(_ handler: @escaping @Sendable () -> Void) {
            self.handler = handler
        }

        @discardableResult
        func fire() -> Bool {
            let call: (@Sendable () -> Void)? = lock.withLock {
                let current = handler
                handler = nil
                return current
            }
            guard let call else { return false }
            call()
            return true
        }
    }
}
