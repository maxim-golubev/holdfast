//
//  UserNotice.swift
//  Holdfast
//

import AppKit
import Foundation
import UserNotifications

/// How the app tells the user something: notifications, and modal alerts that do not hold up a recording
enum UserNotice {
    /// Runs `block` on the main thread as a run loop block in `.default` mode. For everything that shows a modal
    /// alert or terminates the app: a modal alert inside `DispatchQueue.main.async` holds up every block queued
    /// behind it (including the work that stops and finishes a recording), while `.common` mode would re-enter an
    /// active `NSAlert.runModal()` or open menu and deadlock termination. Any thread.
    static func onMainRunLoop(_ block: @escaping @MainActor () -> Void) {
        RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated(block) }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
    
    private struct QueuedAlert {
        let level: NSAlert.Style
        let title: String
        let message: String
        let button1: String
        let button2: String
        let onDismiss: (@Sendable (NSApplication.ModalResponse) -> Void)?
    }

    private static let alertLock = NSLock()
    private static var alertQueue = [QueuedAlert]()
    private static var alertPresenting = false
    private static var alertDrainScheduled = false
    private static var alertHandlers = [() -> Void]()

    /// Whether any alert shown via `showAlertLater` or `askAlert` is still pending or on screen. Any thread.
    static var hasPendingAlerts: Bool {
        alertLock.withLock { alertPresenting || !alertQueue.isEmpty }
    }

    /// Schedules the serialized FIFO alert queue on the main run loop in `.default` and `.modalPanel` modes
    /// (excluding `.eventTracking`). `.modalPanel` ensures tracked alerts still display during `.terminateLater`
    /// (when AppKit pumps only `NSModalPanelRunLoopMode`), while `alertPresenting` prevents concurrent alerts
    /// from nesting `runModal()` inside `runModal()`.
    private static func scheduleAlertDrain() {
        RunLoop.main.perform(inModes: [.default, .modalPanel]) {
            MainActor.assumeIsolated { drainAlertQueue() }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    private static func enqueueAlert(_ alert: QueuedAlert) {
        let shouldSchedule = alertLock.withLock { () -> Bool in
            alertQueue.append(alert)
            guard !alertPresenting, !alertDrainScheduled else { return false }
            alertDrainScheduled = true
            return true
        }
        if shouldSchedule { scheduleAlertDrain() }
    }

    @MainActor
    private static func drainAlertQueue() {
        let next = alertLock.withLock { () -> QueuedAlert? in
            alertDrainScheduled = false
            guard !alertPresenting, !alertQueue.isEmpty else { return nil }
            alertPresenting = true
            return alertQueue.removeFirst()
        }
        guard let next else { return }

        let response = createAlert(level: next.level, title: next.title, message: next.message,
                                   button1: next.button1, button2: next.button2).runInFront()

        let (shouldSchedule, handlers) = alertLock.withLock { () -> (Bool, [() -> Void]) in
            alertPresenting = false
            if !alertQueue.isEmpty {
                let schedule = !alertDrainScheduled
                if schedule { alertDrainScheduled = true }
                return (schedule, [])
            }
            let pending = alertHandlers
            alertHandlers = []
            return (false, pending)
        }

        // Resume any `askAlert` caller before firing `whenAlertsDismissed` handlers so its continuation runs
        // ahead of quit-readiness re-checks queued behind it on the main queue.
        next.onDismiss?(response)
        if shouldSchedule {
            scheduleAlertDrain()
        } else if !handlers.isEmpty {
            DispatchQueue.main.async { handlers.forEach { $0() } }
        }
    }

    /// A modal alert on the main thread that does not hold up the caller. Any thread.
    static func showAlertLater(title: String, message: String) {
        enqueueAlert(QueuedAlert(level: .critical, title: title, message: message, button1: "OK", button2: "", onDismiss: nil))
    }

    /// Shows a modal alert on the main run loop without holding up the main queue and returns the button chosen.
    /// Counted alongside `showAlertLater` so quitting waits until it is dismissed.
    static func askAlert(level: NSAlert.Style = .warning, title: String, message: String, button1: String, button2: String = "") async -> NSApplication.ModalResponse {
        await withCheckedContinuation { continuation in
            enqueueAlert(QueuedAlert(level: level, title: title, message: message, button1: button1, button2: button2, onDismiss: { response in
                continuation.resume(returning: response)
            }))
        }
    }

    /// Main thread. Runs `handler` once every alert asked for with `showAlertLater` or `askAlert` has been shown
    /// and dismissed; at once when none is waiting. Quitting waits for it, so that the report of a failure is seen.
    static func whenAlertsDismissed(_ handler: @escaping () -> Void) {
        let waiting = alertLock.withLock { () -> Bool in
            let pending = alertPresenting || !alertQueue.isEmpty
            if pending { alertHandlers.append(handler) }
            return pending
        }
        if !waiting { handler() }
    }
    
    /// For a failure that must not be missed: a notification (unless notifications are off), and an alert because
    /// notifications may be off or silenced. It also goes into the recordings log.
    static func reportFailure(title: String, message: String) {
        RecLog.write("\(title): \(message)")
        showNotification(.problem, title: title, body: message, id: "holdfast.error.\(UUID().uuidString)")
        showAlertLater(title: title, message: message)
    }

    /// Posts a notification when the "Notifications" setting allows its kind: a problem with the default sound, a
    /// finished recording or export without one
    static func showNotification(_ kind: Notifications.Kind, title: String, body: String, id: String) {
        guard AppSettings.notifications.posts(kind) else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = kind == .problem ? UNNotificationSound.default : nil
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error { RecLog.write("A notification could not be posted: \(error.localizedDescription)") }
        }
    }
    
    static func openPrivacySettings(_ pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
        NSWorkspace.shared.open(url)
    }
}
