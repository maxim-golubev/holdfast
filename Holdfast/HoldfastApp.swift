//
//  HoldfastApp.swift
//  Holdfast
//
//  Created by apple on 2024/4/16.
//

import AppKit
import SwiftUI
import ScreenCaptureKit
import UserNotifications
import KeyboardShortcuts

let mousePointer = NSWindow(contentRect: NSRect(x: -70, y: -70, width: 70, height: 70), styleMask: [.borderless], backing: .buffered, defer: false)
let screenMagnifier = NSWindow(contentRect: NSRect(x: -402, y: -402, width: 402, height: 348), styleMask: [.borderless], backing: .buffered, defer: false)
let countdownPanel = CountdownPanel(contentRect: NSRect(x: 0, y: 0, width: 120, height: 120), styleMask: [.fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)

@main
struct HoldfastApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    var body: some Scene {
        DocumentGroup(newDocument: QmaPackage()) { file in
            if let fileURL = file.fileURL {
                QmaPlayerView(document: file.$document, fileURL: fileURL)
                    .frame(minWidth: 400, minHeight: 100, maxHeight: 100)
                    .focusable(false)
            }
        }
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .saveItem) {}
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .textEditing) {}
            // An audio package has nothing to print, and there is no help book: "Holdfast Help" only said so
            CommandGroup(replacing: .printItem) {}
            CommandGroup(replacing: .help) {}
        }
        
        Settings {
            SettingsView()
        }
        .handlesExternalEvents(matching: [])
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    /// The delegate SwiftUI created for `@NSApplicationDelegateAdaptor`, which is the one the app's events go to. `NSApp.delegate` is a SwiftUI object that forwards to it, so it is noted when it is created.
    private static var created: AppDelegate?
    static var shared: AppDelegate { created ?? AppDelegate() }
    
    override init() {
        super.init()
        // SwiftUI creates its delegate before any view or script command asks for `shared`; nothing else creates one
        AppDelegate.created = self
    }
    
    private var isMagnifierCapturing = false
    private var pendingMagnifierEvent: NSEvent?
    /// The monitors that drive the mouse highlight and the magnifier of a recording
    private var recordingMouseMonitor: Any?
    private var recordingMouseMonitorLocal: Any?
    /// The area selector's, which shows it again on the display the pointer moves to. One at most.
    private var areaSelectorMonitor: Any?
    private var tracksMouseForRecording = false
    private var mousePointerHost: NSHostingView<MousePointerView>?
    private var screenMagnifierHost: NSHostingView<ScreenMagnifier>?
    /// SIGTERM (`kill`, `killall`, a forced shutdown) quits like Quit does, which closes a running recording first
    private var terminateSignal: DispatchSourceSignal?
    
    func mousePointerReLocation(event: NSEvent) {
        if event.type == .scrollWheel { return }
        if !AppSettings.highlightMouse || withRecorder({ !$0.hasStream || $0.streamType == .window }) {
            mousePointer.orderOut(nil)
            return
        }
        let mouseLocation = NSEvent.mouseLocation
        var windowFrame = mousePointer.frame
        windowFrame.origin = NSPoint(x: mouseLocation.x - windowFrame.width / 2, y: mouseLocation.y - windowFrame.height / 2)
        // One hosting view for the whole run, not a new one for every mouse event
        if let host = mousePointerHost {
            host.rootView = MousePointerView(event: event)
            if mousePointer.contentView !== host { mousePointer.contentView = host }
        } else {
            let host = NSHostingView(rootView: MousePointerView(event: event))
            mousePointerHost = host
            mousePointer.contentView = host
        }
        mousePointer.setFrameOrigin(windowFrame.origin)
        mousePointer.orderFront(nil)
    }
    
    func screenMagnifierReLocation(event: NSEvent) {
        if !withRecorder({ $0.isMagnifierEnabled }) { screenMagnifier.orderOut(nil); return }
        // Captures are asynchronous: run one at a time and keep only the latest event that arrived meanwhile
        if isMagnifierCapturing { pendingMagnifierEvent = event; return }
        isMagnifierCapturing = true
        let mouseLocation = NSEvent.mouseLocation
        let origin = NSPoint(x: mouseLocation.x - screenMagnifier.frame.width / 2, y: mouseLocation.y - screenMagnifier.frame.height / 2)
        let rect = NSRect(x: mouseLocation.x - 67, y: mouseLocation.y - 58, width: 134, height: 116)
        NSImage.createScreenShot(of: rect) { [self] image in
            isMagnifierCapturing = false
            if let image, withRecorder({ $0.isMagnifierEnabled }) {
                if let host = screenMagnifierHost {
                    host.rootView = ScreenMagnifier(screenShot: image)
                    if screenMagnifier.contentView !== host { screenMagnifier.contentView = host }
                } else {
                    let host = NSHostingView(rootView: ScreenMagnifier(screenShot: image))
                    screenMagnifierHost = host
                    screenMagnifier.contentView = host
                }
                screenMagnifier.setFrameOrigin(origin)
                screenMagnifier.orderFront(nil)
            }
            if let next = pendingMagnifierEvent {
                pendingMagnifierEvent = nil
                screenMagnifierReLocation(event: next)
            }
        }
    }
    
    /// Main thread. From here on a video recording runs, which may show the mouse highlight and the magnifier.
    func startRecordingMouseMonitor() {
        tracksMouseForRecording = true
        updateRecordingMouseMonitor()
    }
    
    /// Main thread. The recording is over.
    func stopRecordingMouseMonitor() {
        tracksMouseForRecording = false
        updateRecordingMouseMonitor()
    }
    
    /// Main thread. Every mouse event of the system is only listened to while something is drawn from it: during a
    /// video recording with "Highlight the Cursor" on or the magnifier switched on. Called when any of the
    /// three changes.
    func updateRecordingMouseMonitor() {
        let highlight = tracksMouseForRecording && AppSettings.highlightMouse
        let magnifier = tracksMouseForRecording && withRecorder({ $0.isMagnifierEnabled })
        let mask: NSEvent.EventTypeMask = [.scrollWheel, .mouseMoved, .rightMouseUp, .rightMouseDown, .rightMouseDragged, .leftMouseUp, .leftMouseDown, .leftMouseDragged, .otherMouseUp, .otherMouseDown, .otherMouseDragged]
        if highlight || magnifier {
            if recordingMouseMonitor == nil {
                recordingMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
                    self?.mousePointerReLocation(event: event)
                    self?.screenMagnifierReLocation(event: event)
                }
            }
            if recordingMouseMonitorLocal == nil {
                recordingMouseMonitorLocal = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                    self?.mousePointerReLocation(event: event)
                    self?.screenMagnifierReLocation(event: event)
                    return event
                }
            }
        } else {
            if let monitor = recordingMouseMonitor {
                NSEvent.removeMonitor(monitor)
                recordingMouseMonitor = nil
            }
            if let monitor = recordingMouseMonitorLocal {
                NSEvent.removeMonitor(monitor)
                recordingMouseMonitorLocal = nil
            }
        }
        // No event may come any more to take them off the screen
        if !highlight { mousePointer.orderOut(nil) }
        if !magnifier { screenMagnifier.orderOut(nil) }
    }
    
    /// Removes the area selector's monitor, and the mouse highlight
    func stopAreaSelectorMonitor() {
        mousePointer.orderOut(nil)
        if let monitor = areaSelectorMonitor { NSEvent.removeMonitor(monitor); areaSelectorMonitor = nil }
    }

    /// Shows the area selector on the display with the pointer, and again on each display the pointer moves to,
    /// until it is closed. One that is open already, from another menu or display, goes first with its monitor.
    func showAreaSelectorFollowingPointer() {
        stopAreaSelectorMonitor()
        for w in NSApp.windows(.areaSelector, .areaPanel) { w.close() }
        guard showAreaSelector(size: AppDelegate.firstAreaSize) else {
            UserNotice.showAlertLater(title: "Failed to Record", message: "The display under the pointer was not found. Try again.")
            return
        }
        var currentDisplay = ScreenContent.getSCDisplayWithMouse()
        areaSelectorMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .rightMouseDown, .leftMouseDown, .otherMouseDown]) { [self] _ in
            let display = ScreenContent.getSCDisplayWithMouse()
            guard display != currentDisplay else { return }
            currentDisplay = display
            // Only the selector's own windows: a recording's frame, Settings or a trimmer stay
            for w in NSApp.windows(.areaSelector, .areaPanel) { w.close() }
            showAreaSelector(size: AppDelegate.firstAreaSize)
        }
    }

    /// The area a display's selector opens with when none was chosen on it before
    private static let firstAreaSize = NSSize(width: 600, height: 450)
    
    /// Without this the system shows no banner while the app is active, which it is right after Start was clicked
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }
    
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // While a recording is starting, running or still being saved, quitting would leave a file that was not
        // closed, or one under its temporary name with unmixed audio. The recorder stops it (a no-op when it already
        // is) and replies when its files are final. The same goes for a recording of an earlier run that is being
        // mixed, and the report of a failure is seen first: the notification alone may be off or silenced.
        // Meanwhile the main run loop keeps running.
        let now = withRecorder { $0.canQuit(orReply: { NSApp.reply(toApplicationShouldTerminate: true) }) }
        return now ? .terminateNow : .terminateLater
    }
    
    func applicationWillTerminate(_ aNotification: Notification) {
        // applicationShouldTerminate has waited for the recording, so there is nothing left to do here. Should the
        // app ever be terminated past it, the recording is stopped the same way and given a moment to be saved:
        // the run loop is run, not blocked, because saving continues on the main thread. That works only outside a
        // main-queue block, which is why every terminate of the app's own runs as a run loop block.
        // The log is written in the background: its last lines (where the recording was saved) must reach the file.
        // A process tap left by a recording that could not be stopped in time is torn down first; being private to
        // the process, it would go with it anyway. A raw microphone is public and would stay: this process's own go.
        defer {
            SystemAudioSource.stopAll()
            let removed = RawMic.removeOwn()
            if removed > 0 { RecLog.write("Microphone: removed \(removed) raw microphone(s) whose recording did not stop in time") }
            RecLog.flush()
        }
        let needsWait: () -> Bool = {
            withRecorder { $0.state != .idle || $0.recovery.isRunning || $0.exportsRunning > 0 }
        }
        guard needsWait() else { return }
        withRecorder { $0.stop() }
        let deadline = Date.now.addingTimeInterval(30)
        while needsWait() && Date.now < deadline {
            RunLoop.current.run(mode: .default, before: Date.now.addingTimeInterval(0.1))
        }
    }
    
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.pathExtension.lowercased() == RecordingFileStore.packageEnding {
                NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
                    if let error {
                        UserNotice.showAlertLater(title: "Recording Not Opened", message: String(format: "%@ could not be opened: %@", url.lastPathComponent, error.localizedDescription))
                    }
                }
                closeMainWindow()
            } else if TrimmerModel.canTrim(url) {
                openTrimmer(url, random: true)
                closeMainWindow()
            } else {
                UserNotice.showAlertLater(title: "File Not Supported", message: String(format: "%@ cannot be opened in Holdfast. Only MOV, MP4, and .qma files are supported.", url.lastPathComponent))
            }
        }
    }
    
    func applicationWillFinishLaunching(_ notification: Notification) {
        // The default action would end the process at once, leaving a recording unclosed and unmixed. Terminate
        // runs as a run loop block: called inside a main-queue block, its wait for the reply would hold up the main
        // queue, and with it the stop it waits for.
        signal(SIGTERM, SIG_IGN)
        let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        terminate.setEventHandler { UserNotice.onMainRunLoop { NSApp.terminate(nil) } }
        terminate.resume()
        terminateSignal = terminate
        // Failure injection for device tests: its environment variables are read here, once, and logged when set
        TapFailureInjection.launch.launchLines.forEach { RecLog.write($0) }
        // Before anything reads the Dock and menu bar settings
        AppSettings.migrate()
        ScreenContent.updateAvailableContentSync()
        
        let process = NSWorkspace.shared.runningApplications.filter({ $0.bundleIdentifier == Bundle.main.bundleIdentifier })
        if process.count > 1 {
            UserNotice.onMainRunLoop {
                _ = createAlert(title: "Holdfast Is Already Running", message: "Another copy of Holdfast is already open. This copy quits.", button1: "Quit").runInFront()
                NSApp.terminate(nil)
            }
        } else {
            // Raw microphones are public devices that Core Audio keeps until they are removed: those a crash or a
            // kill left. Not while another copy runs, whose recording may be capturing through one.
            let removed = RawMic.removeLeftovers()
            if removed > 0 { RecLog.write("Microphone: removed \(removed) raw microphone(s) left by an earlier run") }
        }
        
        // Whether the Mac encodes HEVC in hardware is asked once, here, not when the first recording starts
        _ = Encoder.preferred
        // Before any recording: a device change while the first one starts must reach it
        MicDevices.watch()
        // A menu bar app (`LSUIElement`) unless the Dock icon is asked for
        if AppSettings.showOnDock { NSApp.setActivationPolicy(.regular) }
        
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if let error = error { RecLog.write("Notification authorization denied: \(error.localizedDescription)") }
        }
        
        // The windows that go with a recording or its start are on every Space, a full-screen app's included: an
        // app that is not active shows a window there only when it is a full-screen auxiliary
        for window in [mousePointer, screenMagnifier, countdownPanel] {
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        }
        mousePointer.title = "Mouse Pointer"
        mousePointer.level = .screenSaver
        mousePointer.ignoresMouseEvents = true
        mousePointer.isReleasedWhenClosed = false
        mousePointer.backgroundColor = NSColor.clear
        
        screenMagnifier.title = "Screen Magnifier"
        screenMagnifier.level = .floating
        screenMagnifier.ignoresMouseEvents = true
        screenMagnifier.isReleasedWhenClosed = false
        screenMagnifier.backgroundColor = NSColor.clear
        
        countdownPanel.title = "Countdown Panel"
        countdownPanel.identifier = .countdownPanel
        countdownPanel.level = .statusBar
        countdownPanel.isReleasedWhenClosed = false
        countdownPanel.isMovableByWindowBackground = false
        countdownPanel.backgroundColor = NSColor.clear
        
        KeyboardShortcuts.onKeyDown(for: .showPanel) { [self] in openMainPanel() }
        KeyboardShortcuts.onKeyDown(for: .saveFrame) {
            withRecorder { recorder in
                guard recorder.hasStream, let session = recorder.session, !session.savePicture() else { return }
                UserNotice.showNotification(.problem, title: "No Frame to Save", body: "This recording has only audio, so there is no picture to save.", id: "holdfast.frame.\(UUID().uuidString)")
            }
        }
        KeyboardShortcuts.onKeyDown(for: .screenMagnifier) { [self] in
            guard withRecorder({ $0.hasStream }) else { return }
            withRecorder { $0.session?.isMagnifierEnabled.toggle() }
            updateRecordingMouseMonitor()
        }
        // During a countdown there is no recording yet: the pending start is cancelled, as its Cancel button does
        KeyboardShortcuts.onKeyDown(for: .stop) { [self] in if !cancelCountdown() { withRecorder { $0.stop() } } }
        KeyboardShortcuts.onKeyDown(for: .pauseResume) { withRecorder { if $0.hasStream { $0.togglePause() } } }
        KeyboardShortcuts.onKeyDown(for: .muteMicrophone) { withRecorder { $0.toggleMicrophoneMute() } }
        KeyboardShortcuts.onKeyDown(for: .startWithAudio) { [self] in
            startWithFreshContent { recorder in
                closeAllWindow()
                recorder.start(type: .systemaudio, display: ScreenContent.getSCDisplayWithMouse(), windows: nil, applications: nil, fastStart: true)
            }
        }
        KeyboardShortcuts.onKeyDown(for: .startWithScreen) { [self] in
            startWithFreshContent { recorder in
                closeAllWindow()
                recorder.start(type: .screen, display: ScreenContent.getSCDisplayWithMouse(), windows: nil, applications: nil, fastStart: true)
            }
        }
        KeyboardShortcuts.onKeyDown(for: .startWithArea) { [self] in
            guard withRecorder({ $0.canStart() }) else { return }
            closeAllWindow()
            chooseArea()
        }
        KeyboardShortcuts.onKeyDown(for: .startWithWindow) { [self] in
            // Asked now: by the time the list is there, another application may be in front
            let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
            startWithFreshContent { recorder in
                closeAllWindow()
                guard let pid = pid, let scWindow = ScreenContent.getWindows().first(where: { $0.owningApplication?.processID == pid && $0.title != "" && $0.isOnScreen }) else {
                    UserNotice.showAlertLater(title: "Failed to Record", message: "No window of the frontmost application was found.")
                    return
                }
                recorder.start(type: .window, display: ScreenContent.getSCDisplayWithMouse(), windows: [scWindow], applications: nil, fastStart: true)
            }
        }
        withRecorder { _ in StatusItemController.shared.install() }
    }
    
    func applicationDidFinishLaunching(_ aNotification: Notification) {
        closeAllWindow()
        ScreenSharingPrivacy.start()
        // In the save folder and in every folder recorded to before that may still hold an interrupted recording.
        // A folder found without one is forgotten, unless a recording that is not final yet is being written there.
        withRecorder { recorder in
            recorder.recovery.start(in: AppSettings.saveDirectory, remembered: AppSettings.recordingFolders) { folders in
                let inUse = Set(RecorderController.shared.basesInUse.map { ($0 as NSString).deletingLastPathComponent })
                let kept = RecordingFolders.forgetting(folders, in: AppSettings.recordingFolders, keeping: inUse)
                if kept != AppSettings.recordingFolders { AppSettings.recordingFolders = kept }
            }
        }
        // Holdfast starts in the menu bar. Opened by the user, it shows its panel only when "Open the Panel When
        // Holdfast Opens" says so, or when it has neither a menu bar item nor a Dock icon: nothing else would show
        // that it launched (`AppSettings.opensPanelAtLaunch`). Started at login, it waits until it is wanted.
        let launch = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = launch?.eventID == kAEOpenApplication
            && launch?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        if !atLogin && AppSettings.opensPanelAtLaunch { openMainPanel() }
    }
    
    /// A start that works from the list of screens and windows without a selector having fetched it: the list is
    /// fetched first, because the one from the launch does not know a display connected or a window opened since.
    /// `start` runs on the main thread, if a recording can still be started by then.
    func startWithFreshContent(_ start: @escaping @MainActor (RecorderController) -> Void) {
        guard withRecorder({ $0.canStart() }) else { return }
        ScreenContent.updateAvailableContent {
            DispatchQueue.main.async {
                withRecorder { recorder in
                    guard recorder.canStart() else { return }
                    start(recorder)
                }
            }
        }
    }

    /// "Open Main Panel" in the menus and its hotkey: shows the panel unless it is there, a recording has its stream
    /// or a countdown runs (the panel would stay up through the recording it starts), whatever other windows are open.
    func openMainPanel() {
        guard withRecorder({ !$0.hasStream }), !countdownPanel.isVisible else { return }
        if !NSApp.windows(.mainPanel).contains(where: { $0.isVisible }) { showMainPanel() }
        NSApp.activate()
    }

    /// Holdfast opened again while it runs (from Finder, Spotlight, Launchpad) or a click on its Dock icon: the main
    /// panel, unless another window of the app is open (audio players aside), which comes to the front instead, a
    /// recording has its stream or a countdown runs. The app is activated either way: without a Dock icon nothing
    /// else brings its windows forward.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard withRecorder({ !$0.hasStream }), !countdownPanel.isVisible else { return false }
        let open = NSApp.windows.filter { $0.isVisible && $0.title != "Item-0" && !$0.title.isEmpty && !$0.title.lowercased().contains(".qma") }
        if open.isEmpty { showMainPanel() }
        NSApp.activate()
        return false
    }
    
    /// The status item's commands under the Dock icon too, which is there when the status item is out of sight
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        return withRecorder { _ in StatusItemController.shared.dockMenu() }
    }
}

func closeMainWindow() {
    for w in NSApp.windows(.mainPanel) { w.close() }
}

/// Main thread. The dashed frame around the recorded area, which a selector puts up before it asks for the start.
func closeAreaOverlay() {
    for w in NSApp.windows(.areaOverlay) { w.close() }
}

/// Closes Holdfast's selector and panel windows by identifier, leaving Settings, modal open/save panels,
/// trimmers, audio players, alerts, and previews untouched. The click-a-window picker and countdown end with them.
func closeAllWindow() {
    WindowHighlighter.shared.cancel()
    AppDelegate.shared.stopAreaSelectorMonitor()
    _ = AppDelegate.shared.cancelCountdown()
    for w in NSApp.windows(.mainPanel, .screenSelector, .appSelector, .windowSelector, .areaSelector, .areaPanel, .areaOverlay, .screenCover, .countdownPanel) {
        w.close()
    }
}

/// A tip that is shown until "Don't Remind Me Again" is chosen. Return is OK: it shows the tip again next time.
func tips(_ message: String, id: String) {
    let never = AppSettings.dismissedTips
    if never.contains(id) { return }
    let alert = createAlert(title: Bundle.main.appName + " Tips", message: message, button1: "OK", button2: "Don't Remind Me Again").runInFront()
    if alert == .alertSecondButtonReturn { AppSettings.dismissedTips = never + [id] }
}

func createAlert(level: NSAlert.Style = .warning, title: String, message: String, button1: String, button2: String = "") -> NSAlert {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = message
    alert.addButton(withTitle: button1)
    if button2 != "" { alert.addButton(withTitle: button2) }
    alert.alertStyle = level
    return alert
}

func showAlertSyncOnMainThread(level: NSAlert.Style = .warning, title: String, message: String, button1: String, button2: String = "") -> NSApplication.ModalResponse {
    // Waiting for the main queue on the main thread would never return
    if Thread.isMainThread {
        return createAlert(level: level, title: title, message: message, button1: button1, button2: button2).runInFront()
    }
    var response: NSApplication.ModalResponse = .abort
    let semaphore = DispatchSemaphore(value: 0)
    
    // A run loop block: an alert inside a main queue block would hold up everything queued behind it while it is open
    UserNotice.onMainRunLoop {
        let alert = createAlert(level: level, title: title, message: message, button1: button1, button2: button2)
        response = alert.runInFront()
        semaphore.signal()
    }
    
    semaphore.wait()
    return response
}

extension NSAlert {
    /// `runModal` with the app activated first. Holdfast has no Dock icon unless it is asked for, so it is usually not
    /// the active app: its alert would open behind the app in front, unseen, and hold everything up meanwhile.
    func runInFront() -> NSApplication.ModalResponse {
        NSApp.activate()
        return runModal()
    }
}

extension Bundle {
    /// The name the app shows for itself: its display name, its bundle name, or else its file name without ".app"
    var appName: String {
        return object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? bundleURL.deletingPathExtension().lastPathComponent
    }
}

extension NSImage {
    /// Captures `rect` (global AppKit screen coordinates) without this app's own windows.
    /// Only the display containing the centre of `rect` is captured; parts of `rect` outside it are left transparent.
    /// The completion handler runs on the main queue.
    static func createScreenShot(of rect: NSRect, completion: @escaping (NSImage?) -> Void) {
        let center = NSPoint(x: rect.midX, y: rect.midY)
        guard let content = ScreenContent.availableContent,
              let screen = NSScreen.screens.first(where: { NSMouseInRect(center, $0.frame, false) }),
              let display = content.displays.first(where: { $0.displayID == screen.displayID }) else {
            completion(nil)
            return
        }
        // sourceRect must stay inside the display, so capture only the visible part and pad the rest
        let visible = rect.intersection(screen.frame)
        if visible.isEmpty { completion(nil); return }
        let ownApps = content.applications.filter({ $0.bundleIdentifier == Bundle.main.bundleIdentifier })
        let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
        let factor = screen.backingScaleFactor
        let conf = SCStreamConfiguration()
        // sourceRect is relative to the display, in points, with a top-left origin
        conf.sourceRect = CGRect(x: visible.minX - screen.frame.minX, y: screen.frame.maxY - visible.maxY, width: visible.width, height: visible.height)
        conf.width = max(1, Int(visible.width * factor))
        conf.height = max(1, Int(visible.height * factor))
        conf.showsCursor = false
        SCScreenshotManager.captureImage(contentFilter: filter, configuration: conf) { cgImage, error in
            if let error = error { RecLog.write("Screenshot failed: \(error.localizedDescription)") }
            var image: NSImage?
            if let cgImage {
                let part = NSImage(cgImage: cgImage, size: visible.size)
                if visible == rect {
                    image = part
                } else {
                    let offset = NSPoint(x: visible.minX - rect.minX, y: visible.minY - rect.minY)
                    image = NSImage(size: rect.size, flipped: false) { _ in
                        part.draw(in: NSRect(origin: offset, size: visible.size))
                        return true
                    }
                }
            }
            DispatchQueue.main.async { completion(image) }
        }
    }
}
