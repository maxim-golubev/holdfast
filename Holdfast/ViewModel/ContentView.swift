//
//  ContentView.swift
//  Holdfast
//
//  Created by apple on 2024/4/16.
//

import SwiftUI
import ScreenCaptureKit

/// The main panel: what to record, the microphone, Settings. Shown as a floating panel that is as large as
/// this view asks for (`AppDelegate.showMainPanel`).
struct ContentView: View {
    @AppStorage(AppSettings.$showOnDock) private var showOnDock: Bool
    @AppStorage(AppSettings.$showMenubar) private var showMenubar: Bool

    var appDelegate = AppDelegate.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                tile("System Audio", "waveform", help: "Record what the Mac plays, without video") { $0.recordSystemAudio() }
                tile("Screen", "tv.inset.filled", help: "Choose a screen to record") { $0.chooseScreen() }
                tile("Screen Area", "viewfinder", help: "Choose a part of the screen to record") { $0.chooseArea() }
                tile("Application", "app", help: "Choose one or more applications to record") { $0.chooseApplication() }
                tile("Window", "macwindow", help: "Choose one or more windows to record") { $0.chooseWindow() }
            }
            Divider()
            HStack(spacing: 8) {
                MicToggle().toggleStyle(.checkbox)
                MicPicker()
                    .labelsHidden()
                    .frame(maxWidth: 220)
                Spacer(minLength: 16)
                Button {
                    closeMainWindow()
                    appDelegate.openSettings()
                } label: {
                    Label("Settings…", systemImage: "gearshape")
                }
                .help("Open the settings window")
                // Without a Dock icon and a menu bar item there is no other way to quit
                if !showOnDock && !showMenubar {
                    Button(role: .destructive) {
                        NSApp.terminate(nil)
                    } label: {
                        Label("Quit", systemImage: "xmark.circle")
                    }
                    .help("Quit Holdfast")
                }
                Button("Close") { closeMainWindow() }
                    .help("Close this panel (Esc)")
            }
        }
        .padding(16)
        .fixedSize()
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .environment(\.controlActiveState, .active)
    }

    private func tile(_ title: String, _ symbol: String, help: String, action: @escaping (AppDelegate) -> Void) -> some View {
        Button {
            appDelegate.startIfAllowed(action)
        } label: {
            VStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 30))
                    .frame(height: 38)
                Text(title)
            }
        }
        .buttonStyle(TileButtonStyle())
        .help(help)
        .accessibilityLabel("Record \(title)")
    }
}

/// A large square button of the main panel, tinted under the pointer
struct TileButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Tile(configuration: configuration)
    }

    private struct Tile: View {
        let configuration: Configuration
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .padding(.vertical, 10)
                .frame(minWidth: 104)
                .background(Color.primary.opacity(configuration.isPressed ? 0.25 : (isHovered ? 0.12 : 0)), in: RoundedRectangle(cornerRadius: 8))
                .contentShape(RoundedRectangle(cornerRadius: 8))
                .onHover { isHovered = $0 }
        }
    }
}

// The running countdown, kept outside the view so a pending start can be cancelled from anywhere
private var countdownTimer: Timer?
private var countdownActive = false

struct CountdownView: View {
    @State var countdownValue: Int = 0
    var atEnd: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Text("\(countdownValue)")
                .font(.system(size: 72))
                .monospacedDigit()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel(countdownValue == 1 ? "Recording starts in 1 second" : "Recording starts in \(countdownValue) seconds")
            Button {
                AppDelegate.shared.cancelCountdown()
            } label: {
                Text("Cancel")
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity)
                    .background(Color.white.opacity(0.2))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Cancel the recording that is about to start")
        }
        .foregroundStyle(.white)
        .frame(width: 120, height: 120)
        .background(Color.mypurple.environment(\.colorScheme, .dark))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .onAppear {
            guard countdownActive, countdownPanel.isVisible else { return }
            countdownTimer?.invalidate()
            let timer = Timer(timeInterval: 1.0, repeats: true) { timer in
                // The panel is the countdown: once it is closed, by whatever closed it, nothing is started
                guard countdownActive, countdownPanel.isVisible else {
                    timer.invalidate()
                    if countdownTimer === timer { countdownTimer = nil }
                    countdownActive = false
                    return
                }
                if countdownValue > 1 {
                    countdownValue -= 1
                } else {
                    timer.invalidate()
                    countdownTimer = nil
                    countdownActive = false
                    countdownPanel.close()
                    atEnd()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            countdownTimer = timer
        }
    }
}


extension AppDelegate {
    // What the tiles of the main panel and the items of the status item's menu do

    /// How the tiles and the menu items start: a start that cannot happen now (the app waits to quit) is refused
    /// with its alert at once, not after a selector and a countdown, and one asked for while a recording starts or
    /// runs does nothing. Recordings that are still being saved hold up no start.
    func startIfAllowed(_ action: (AppDelegate) -> Void) {
        guard withRecorder({ $0.canStart() }) else { return }
        NSApp.activate()
        action(self)
    }

    func recordSystemAudio() {
        closeMainWindow()
        startWithFreshContent { [self] _ in
            // The display is only where the countdown is shown and what the stream is attached to
            guard let display = ScreenContent.getSCDisplayWithMouse() ?? ScreenContent.availableContent?.displays.first else {
                UserNotice.showAlertLater(title: "Failed to Record", message: "No display to record was found.")
                return
            }
            // As every other start: no selector outlives it, whose own Start would be refused while this one records
            closeAllWindow()
            createCountdownPanel(screen: display) {
                withRecorder { $0.start(type: .systemaudio, display: display, windows: nil, applications: nil) }
            }
        }
    }

    func chooseScreen() {
        closeMainWindow()
        createNewWindow(view: ScreenSelector(), title: "Screen Selector", identifier: .screenSelector)
    }

    func chooseArea() {
        closeMainWindow()
        ScreenContent.updateAvailableContent { [self] in
            guard withRecorder({ $0.canStart() }) else { return }
            showAreaSelectorFollowingPointer()
        }
    }

    func chooseApplication() {
        closeMainWindow()
        createNewWindow(view: AppSelector(), title: "App Selector", identifier: .appSelector)
    }

    func chooseWindow() {
        closeMainWindow()
        createNewWindow(view: WinSelector(), title: "Window Selector", identifier: .windowSelector)
    }

    /// The main panel, centred on the screen with the mouse and sized to its content
    func showMainPanel() {
        let content = NSHostingView(rootView: ContentView())
        content.sizingOptions = [.intrinsicContentSize]
        let mainPanel = MainPanel(contentRect: NSRect(origin: .zero, size: content.fittingSize), styleMask: [.fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
        mainPanel.contentView = content
        mainPanel.title = "Holdfast"
        mainPanel.identifier = .mainPanel
        mainPanel.isOpaque = false
        mainPanel.level = .floating
        mainPanel.isRestorable = false
        mainPanel.backgroundColor = .clear
        mainPanel.isReleasedWhenClosed = false
        mainPanel.isMovableByWindowBackground = true
        // Also over a full-screen app, where the hotkey and the menus may open it
        mainPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        if let screen = ScreenContent.getScreenWithMouse() ?? NSScreen.main {
            let visible = screen.visibleFrame
            mainPanel.setFrameOrigin(NSPoint(x: visible.midX - mainPanel.frame.width / 2, y: visible.midY - mainPanel.frame.height / 2))
        } else {
            mainPanel.center()
        }
        ScreenSharingPrivacy.apply(to: mainPanel)
        mainPanel.makeKeyAndOrderFront(self)
    }

    /// Opens the window of the Settings scene with SwiftUI's own action. The action has no state, so the one of
    /// an empty environment is the one a view would get, and AppKit code (the status item's menu) can call it too.
    func openSettings() {
        NSApp.activate()
        EnvironmentValues().openSettings()
    }

    /// False, with nothing shown, when the target display is not among those known (the list could not
    /// be fetched, or the display was connected since)
    @discardableResult
    func showAreaSelector(size: NSSize, display: SCDisplay? = nil, noPanel: Bool = false) -> Bool {
        guard let scDisplay = display ?? ScreenContent.getSCDisplayWithMouse(), let screen = scDisplay.nsScreen else { return false }
        let screenshotWindow = ScreenshotWindow(contentRect: screen.frame, backing: .buffered, defer: false, size: size, force: noPanel)
        screenshotWindow.title = "Area Selector"
        screenshotWindow.identifier = .areaSelector
        ScreenSharingPrivacy.apply(to: screenshotWindow)
        screenshotWindow.orderFrontRegardless()
        if !noPanel {
            // Centred, a little above the Dock, and as large as its content
            let contentView = NSHostingView(rootView: AreaSelector(screen: scDisplay))
            let size = contentView.fittingSize
            let gapAboveDock: CGFloat = 80
            let frame = NSRect(x: screen.frame.midX - size.width / 2, y: screen.visibleFrame.minY + gapAboveDock, width: size.width, height: size.height)
            contentView.focusRingType = .none
            let areaPanel = AreaPanel(contentRect: frame, styleMask: [.fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
            // With the selector it belongs to, which is on a full-screen app's Space too
            areaPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            areaPanel.level = .screenSaver
            areaPanel.title = "Start Recording"
            areaPanel.identifier = .areaPanel
            areaPanel.contentView = contentView
            areaPanel.setFrame(frame, display: true)
            areaPanel.backgroundColor = .clear
            areaPanel.titleVisibility = .hidden
            areaPanel.isReleasedWhenClosed = false
            areaPanel.titlebarAppearsTransparent = true
            areaPanel.isMovableByWindowBackground = true
            ScreenSharingPrivacy.apply(to: areaPanel)
            areaPanel.orderFront(self)
            // The hotkey, the script command and the main panel do not activate the app, and Esc must not go to
            // the app in front
            areaPanel.makeKey()
        }
        return true
    }
    
    /// The dashed frame around the area that is about to be recorded, `border` points outside `rect` (global
    /// screen coordinates). `closeAreaOverlay` takes it away.
    func showAreaOverlay(around rect: NSRect, border: CGFloat) {
        let frame = NSRect(x: Int(rect.origin.x - border), y: Int(rect.origin.y - border),
                           width: Int(rect.width + 2 * border), height: Int(rect.height + 2 * border))
        let window = ClosingWindow(contentRect: frame, styleMask: [.fullSizeContentView], backing: .buffered, defer: false)
        window.hasShadow = false
        window.level = .screenSaver
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        // The area is recorded whatever Space its display shows
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.title = "Area Overlay"
        window.identifier = .areaOverlay
        window.backgroundColor = NSColor.clear
        window.contentView = NSHostingView(rootView: DashWindow())
        ScreenSharingPrivacy.apply(to: window)
        window.orderFront(self)
    }

    /// Cancels a countdown that has not started its recording yet. Returns false if no countdown was running.
    @discardableResult
    func cancelCountdown() -> Bool {
        guard countdownActive || countdownTimer != nil || countdownPanel.isVisible else { return false }
        countdownActive = false
        countdownTimer?.invalidate()
        countdownTimer = nil
        for w in NSApp.windows(.countdownPanel, .areaOverlay) { w.close() }
        return true
    }
    
    /// Runs `action` after the countdown, shown on `screen`; at once when the countdown is off. A display that is
    /// not connected any more is reported instead: the selector that asked has closed, and nothing else would show
    /// that no recording started.
    func createCountdownPanel(screen: SCDisplay, action: @escaping () -> Void) {
        guard let screen = screen.nsScreen else {
            UserNotice.showAlertLater(title: "Failed to Record", message: "The display to record is not connected any more.")
            return
        }
        let countdown = AppSettings.countdown
        if countdown == 0 {
            action()
        } else {
            countdownTimer?.invalidate()
            countdownTimer = nil
            countdownActive = true
            let contentView = NSHostingView(rootView: CountdownView(countdownValue: countdown, atEnd: action))
            let size = contentView.fittingSize
            let frame = NSRect(x: screen.frame.midX - size.width / 2, y: screen.frame.midY - size.height / 2, width: size.width, height: size.height)
            countdownPanel.contentView = contentView
            countdownPanel.setFrame(frame, display: true)
            ScreenSharingPrivacy.apply(to: countdownPanel)
            countdownPanel.makeKeyAndOrderFront(self)
        }
    }
    
    /// A titled window around `view`, centred on the screen with the mouse. It is as large as the view asks for,
    /// or `size` for a view that takes what it is given. `random` moves it a little, so that several do not
    /// cover each other exactly.
    @discardableResult
    func createNewWindow(view: some View, title: String, identifier: NSUserInterfaceItemIdentifier? = nil, size: NSSize? = nil, random: Bool = false, only: Bool = true) -> NSWindow? {
        guard let screen = ScreenContent.getScreenWithMouse() ?? NSScreen.main else { return nil }
        if only { closeAllWindow() }
        let contentView = NSHostingView(rootView: view)
        let size = size ?? contentView.fittingSize
        let visible = screen.visibleFrame
        let shiftX = random ? CGFloat(Int.random(in: -200...200)) : 0
        let shiftY = random ? CGFloat(Int.random(in: -200...200)) : 0
        let maxX = max(visible.minX, visible.maxX - size.width)
        let maxY = max(visible.minY, visible.maxY - size.height)
        let origin = NSPoint(
            x: min(max(visible.midX - size.width / 2 + shiftX, visible.minX), maxX),
            y: min(max(visible.midY - size.height / 2 + shiftY, visible.minY), maxY)
        )
        let window = ClosingWindow(contentRect: NSRect(origin: origin, size: size), styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = title
        window.identifier = identifier
        window.contentView = contentView
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        // Without a Dock icon the app is often not active (the trimmer after a recording, a script command): the
        // window must come to the front and take the keyboard
        NSApp.activate()
        ScreenSharingPrivacy.apply(to: window)
        window.makeKeyAndOrderFront(self)
        window.orderFrontRegardless()
        return window
    }

    /// The trimmer's window. Every way of opening the trimmer goes through here, because its view has no size
    /// of its own and the window has to be given one. A video that has a trimmer open gets that one brought
    /// forward, not a second one.
    func openTrimmer(_ url: URL, random: Bool = false) {
        let file = url.standardizedFileURL
        if let open = NSApp.windows(.trimmer).first(where: { ($0.isVisible || $0.isMiniaturized) && $0.representedURL?.standardizedFileURL == file }) {
            if open.isMiniaturized { open.deminiaturize(self) }
            NSApp.activate()
            open.makeKeyAndOrderFront(self)
            open.orderFrontRegardless()
            return
        }
        let window = createNewWindow(view: VideoTrimmerView(videoURL: url), title: url.lastPathComponent, identifier: .trimmer, size: VideoTrimmerView.windowSize, random: random, only: false)
        window?.representedURL = file
    }
}

extension NSWindow {
    /// Drops `contentView` on the next turn of the main queue so any action, sheet, or completion handler running
    /// inside `close()` unwinds first. Does nothing if the window was reopened or given new content since.
    func clearContentAsync() {
        guard let closing = contentView else { return }
        DispatchQueue.main.async { [weak self, weak closing] in
            guard let self, let closing, !self.isVisible, self.contentView === closing else { return }
            self.contentView = nil
        }
    }
}

/// A window that drops its SwiftUI hosting view asynchronously on close so its view model is freed cleanly
final class ClosingWindow: NSWindow {
    override func close() {
        super.close()
        clearContentAsync()
    }
}

/// The main panel closes with Esc and takes the keyboard although it does not activate the app
final class MainPanel: NSPanel {
    override func cancelOperation(_ sender: Any?) {
        close()
    }
    override var canBecomeKey: Bool {
        return true
    }
    override func close() {
        super.close()
        clearContentAsync()
    }
}

/// The countdown panel floats over full-screen apps and cancels on Esc
final class CountdownPanel: NSPanel {
    override func cancelOperation(_ sender: Any?) {
        AppDelegate.shared.cancelCountdown()
    }
    override var canBecomeKey: Bool {
        return true
    }
    override func close() {
        countdownActive = false
        countdownTimer?.invalidate()
        countdownTimer = nil
        super.close()
        clearContentAsync()
    }
}
