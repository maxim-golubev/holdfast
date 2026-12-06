//
//  ScreenSharingPrivacy.swift
//  Holdfast
//

import AppKit

/// Keeps Holdfast's own windows (the menu bar item, the panel, the preview, Settings) out of other apps' screen
/// sharing and recordings while "Show During Screen Sharing" is off, by marking them `sharingType = .none`, as Paste
/// does. Holdfast's own recordings leave its windows out either way ("hideSelf").
///
/// Every window the app has is checked whenever one appears or changes, so a window made anywhere in the app is
/// covered without knowing about this. Windows that are always left out of captures (the warning panel, the
/// picker's covers) set `.none` themselves; only the windows hidden here are shown again when the setting goes on.
@MainActor
enum ScreenSharingPrivacy {
    private static var observers: [NSObjectProtocol] = []
    /// The windows this hid, and only those
    private static let hidden = NSHashTable<NSWindow>.weakObjects()

    /// Starts watching the app's windows. Once, at launch.
    static func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        // Occlusion, key, and menu tracking catch newly visible windows and menus synchronously without polling
        // on every UI event; menu tracking also re-applies on the next turn for submenu and system menu windows.
        let names: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didBecomeKeyNotification,
            NSMenu.didBeginTrackingNotification
        ]
        for name in names {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { notification in
                let isMenu = notification.name == NSMenu.didBeginTrackingNotification
                let update: @MainActor () -> Void = {
                    apply()
                    if isMenu {
                        DispatchQueue.main.async { apply() }
                    }
                }
                if Thread.isMainThread {
                    MainActor.assumeIsolated(update)
                } else {
                    DispatchQueue.main.async(execute: update)
                }
            })
        }
        apply()
    }

    /// Brings `window` in line with the setting. Must be called on the main thread right before ordering a window
    /// front so it never flashes into screen sharing before notifications fire.
    nonisolated static func apply(to window: NSWindow) {
        MainActor.assumeIsolated {
            // The cursor highlight and the magnifier are drawn to be in the picture (`CaptureSource.filter` takes them
            // into every recording), so they are never hidden from a capture
            guard window !== mousePointer && window !== screenMagnifier else { return }
            if !AppSettings.showDuringScreenSharing {
                guard window.sharingType != .none else { return }
                window.sharingType = .none
                hidden.add(window)
            } else if hidden.contains(window) {
                window.sharingType = .readOnly
                hidden.remove(window)
            }
        }
    }

    /// Brings every window in line with the setting. Cheap: a few windows, a property compared.
    static func apply() {
        for window in NSApp.windows { apply(to: window) }
    }
}
