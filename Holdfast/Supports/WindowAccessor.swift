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
    var onWindowActive: ((NSWindow?) -> Void)?
    var onWindowDeactivate: ((NSWindow?) -> Void)?
    var onWindowClose: (() -> Void)?

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        DispatchQueue.main.async {
            if let window = view.window {
                coordinator.attach(to: window)
                self.onWindowOpen?(window)
            } else {
                self.onWindowOpen?(nil)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onWindowActive = onWindowActive
        context.coordinator.onWindowDeactivate = onWindowDeactivate
        context.coordinator.onWindowClose = onWindowClose
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onWindowActive: onWindowActive,
            onWindowDeactivate: onWindowDeactivate,
            onWindowClose: onWindowClose
        )
    }

    class Coordinator: NSObject {
        weak var window: NSWindow?
        var onWindowActive: ((NSWindow?) -> Void)?
        var onWindowDeactivate: ((NSWindow?) -> Void)?
        var onWindowClose: (() -> Void)?
        private var observers: [NSObjectProtocol] = []

        init(onWindowActive: ((NSWindow?) -> Void)? = nil,
             onWindowDeactivate: ((NSWindow?) -> Void)? = nil,
             onWindowClose: (() -> Void)? = nil) {
            self.onWindowClose = onWindowClose
            self.onWindowActive = onWindowActive
            self.onWindowDeactivate = onWindowDeactivate
        }

        /// Observes the window through NotificationCenter rather than replacing `window.delegate`, so AppKit and
        /// SwiftUI keep their own delegates (such as `DocumentGroup`'s `NSDocument` / `NSWindowController`).
        func attach(to window: NSWindow) {
            detach()
            self.window = window
            let center = NotificationCenter.default
            observers = [
                center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: nil) { [weak self] _ in
                    self?.onWindowClose?()
                },
                center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: nil) { [weak self] _ in
                    guard let self else { return }
                    self.onWindowActive?(self.window)
                },
                center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: nil) { [weak self] _ in
                    guard let self else { return }
                    self.onWindowDeactivate?(self.window)
                }
            ]
        }

        func detach() {
            let center = NotificationCenter.default
            for observer in observers { center.removeObserver(observer) }
            observers = []
        }

        deinit {
            detach()
        }
    }
}
