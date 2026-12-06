//
//  UserNotice.swift
//  Holdfast
//

import AppKit
import Foundation
import UserNotifications

/// How the app tells the user something: notifications, and modal alerts that do not hold up a recording
enum UserNotice {
    /// Runs `block` on the main thread as a run loop block. For everything that shows a modal alert: a modal alert
    /// inside a `DispatchQueue.main.async` block holds up every block queued behind it for as long as it is open,
    /// which includes the work that stops and finishes a recording. Any thread.
    static func onMainRunLoop(_ block: @escaping @MainActor () -> Void) {
        RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated(block) }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
    
    private static let alertLock = NSLock()
    private static var alertsWaiting = 0
    private static var alertHandlers = [() -> Void]()

    /// Whether any alert shown via `showAlertLater` or `askAlert` is still pending or on screen. Any thread.
    static var hasPendingAlerts: Bool {
        alertLock.lock()
        defer { alertLock.unlock() }
        return alertsWaiting > 0
    }
    
    /// A modal alert on the main thread that does not hold up the caller. Any thread.
    static func showAlertLater(title: String, message: String) {
        alertLock.lock()
        alertsWaiting += 1
        alertLock.unlock()
        onMainRunLoop {
            _ = createAlert(level: .critical, title: title, message: message, button1: "OK").runInFront()
            alertLock.lock()
            alertsWaiting -= 1
            let handlers = alertsWaiting == 0 ? alertHandlers : []
            if alertsWaiting == 0 { alertHandlers = [] }
            alertLock.unlock()
            handlers.forEach { $0() }
        }
    }

    /// Shows a modal alert on the main run loop without holding up the main queue and returns the button chosen.
    /// Counted alongside `showAlertLater` so quitting waits until it is dismissed.
    static func askAlert(level: NSAlert.Style = .warning, title: String, message: String, button1: String, button2: String = "") async -> NSApplication.ModalResponse {
        alertLock.withLock { alertsWaiting += 1 }
        return await withCheckedContinuation { continuation in
            onMainRunLoop {
                let response = createAlert(level: level, title: title, message: message, button1: button1, button2: button2).runInFront()
                alertLock.lock()
                alertsWaiting -= 1
                let handlers = alertsWaiting == 0 ? alertHandlers : []
                if alertsWaiting == 0 { alertHandlers = [] }
                alertLock.unlock()
                handlers.forEach { $0() }
                continuation.resume(returning: response)
            }
        }
    }
    
    /// Main thread. Runs `handler` once every alert asked for with `showAlertLater` has been shown and dismissed;
    /// at once when none is waiting. Quitting waits for it, so that the report of a failure is seen.
    static func whenAlertsDismissed(_ handler: @escaping () -> Void) {
        alertLock.lock()
        let waiting = alertsWaiting > 0
        if waiting { alertHandlers.append(handler) }
        alertLock.unlock()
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
