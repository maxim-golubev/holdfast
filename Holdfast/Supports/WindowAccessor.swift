//
//  WindowAccessor.swift
//  Holdfast
//
//  Created by apple on 2024/11/7.
//

import AppKit
import SwiftUI

struct WindowAccessor: NSViewRepresentable {
    var onWindowOpen: ((NSWindow?) -> Void)?
    var onWindowClose: (() -> Void)?

    func makeNSView(context: Context) -> NSView {
        let view = TrackingView()
        let coordinator = context.coordinator
        view.onMoveToWindow = { window in
            coordinator.windowChanged(to: window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onWindowOpen = onWindowOpen
        coordinator.onWindowClose = onWindowClose
        if let window = nsView.window {
            if window.isVisible {
                coordinator.windowChanged(to: window)
            }
        } else {
            coordinator.windowChanged(to: nil)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onWindowOpen: onWindowOpen, onWindowClose: onWindowClose)
    }

    private final class TrackingView: NSView {
        var onMoveToWindow: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onMoveToWindow?(window)
        }
    }

    class Coordinator: NSObject {
        weak var window: NSWindow?
        var onWindowOpen: ((NSWindow?) -> Void)?
        var onWindowClose: (() -> Void)?
        private var isClosed = false
        private var openGeneration = 0
        private var observers: [NSObjectProtocol] = []

        init(onWindowOpen: ((NSWindow?) -> Void)? = nil, onWindowClose: (() -> Void)? = nil) {
            self.onWindowOpen = onWindowOpen
            self.onWindowClose = onWindowClose
        }

        func windowChanged(to window: NSWindow?) {
            guard let window else {
                if self.window != nil || !observers.isEmpty {
                    detach()
                    self.window = nil
                    isClosed = false
                }
                return
            }
            guard window !== self.window else { return }
            attach(to: window)
            notifyOpen(window)
        }

        private func notifyOpen(_ window: NSWindow) {
            openGeneration += 1
            let generation = openGeneration
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window, !self.isClosed, self.openGeneration == generation else { return }
                self.onWindowOpen?(window)
            }
        }

        /// Observes the window through NotificationCenter rather than replacing `window.delegate`, so AppKit and
        /// SwiftUI keep their own delegates (such as `DocumentGroup`'s `NSDocument` / `NSWindowController`).
        /// Observers stay attached while `TrackingView` remains in `window`, so reused windows (like SwiftUI's
        /// `Settings`) notify `onWindowOpen` and `onWindowClose` cleanly across close/reopen cycles.
        private func attach(to window: NSWindow) {
            detach()
            self.window = window
            isClosed = false
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: nil) { [weak self] _ in
                guard let self, !self.isClosed else { return }
                self.isClosed = true
                self.openGeneration += 1
                self.onWindowClose?()
            })
            observers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: nil) { [weak self] _ in
                guard let self, let window = self.window, self.isClosed, window.isVisible else { return }
                self.isClosed = false
                self.notifyOpen(window)
            })
            observers.append(center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: nil) { [weak self] _ in
                guard let self, let window = self.window, self.isClosed, window.isVisible,
                      window.occlusionState.contains(.visible) else { return }
                self.isClosed = false
                self.notifyOpen(window)
            })
        }

        func detach() {
            openGeneration += 1
            let center = NotificationCenter.default
            for observer in observers { center.removeObserver(observer) }
            observers = []
        }

        deinit {
            detach()
        }
    }
}
