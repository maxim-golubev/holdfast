//
//  AppleScript.swift
//  Holdfast
//
//  Created by apple on 2024/9/23.
//

import Foundation
import AppKit
import ScreenCaptureKit

/// Whether a recording can be started now (`RecorderController.startRefusal`): not while one is starting or running
/// or the app waits to quit; a recording that is still being saved holds up nothing. When not, the script gets an error,
/// and no alert: the script reports it, and an alert would come up over the app in front. Script commands run on
/// the main thread.
private func scriptCanStart(_ command: NSScriptCommand) -> Bool {
    guard let refusal = withRecorder({ $0.startRefusal }) else { return true }
    command.scriptErrorNumber = errOSAGeneralError
    switch refusal {
    case .recording: command.scriptErrorString = "A recording is already running."
    case .quitting: command.scriptErrorString = "Holdfast is quitting."
    }
    return false
}

/// Fails a suspended script command with an AppleScript error and resumes it so callers get the error directly
/// instead of a blocking modal alert.
private func finishWithError(_ command: NSScriptCommand, code: Int = errOSAGeneralError, message: String) {
    command.scriptErrorNumber = code
    command.scriptErrorString = message
    command.resumeExecution(withResult: nil)
}

/// `record screen [number]`: that screen, or the screen selector without a number
class selectScreen: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard scriptCanStart(self) else { return nil }
        let number = evaluatedArguments?["index"] as? Int
        suspendExecution()
        ScreenContent.updateAvailableContent { [self] in
            guard scriptCanStart(self) else {
                resumeExecution(withResult: nil)
                return
            }
            closeAllWindow()
            guard let number = number else {
                AppDelegate.shared.chooseScreen()
                resumeExecution(withResult: nil)
                return
            }
            let screens = ScreenContent.availableContent?.displays ?? []
            guard screens.indices.contains(number - 1) else {
                finishWithError(self, message: String(format: "There is no screen number %d. Screens are numbered from 1 to %d.", number, screens.count))
                return
            }
            let screen = screens[number - 1]
            AppDelegate.shared.createCountdownPanel(screen: screen) {
                RecorderController.shared.start(type: .screen, display: screen, windows: nil, applications: nil)
            }
            resumeExecution(withResult: nil)
        }
        return nil
    }
}

/// `record area`: the area selector
class selectArea: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard scriptCanStart(self) else { return nil }
        closeAllWindow()
        AppDelegate.shared.chooseArea()
        return nil
    }
}

/// `record application [named X]`: that application on the one screen it has windows on, or the selector
class selectApps: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard scriptCanStart(self) else { return nil }
        let name = evaluatedArguments?["name"] as? String
        suspendExecution()
        ScreenContent.updateAvailableContent { [self] in
            guard scriptCanStart(self) else {
                resumeExecution(withResult: nil)
                return
            }
            closeAllWindow()
            guard let name = name else {
                AppDelegate.shared.chooseApplication()
                resumeExecution(withResult: nil)
                return
            }
            guard let app = ScreenContent.availableContent?.applications.first(where: { $0.applicationName == name }) else {
                finishWithError(self, message: String(format: "No running application is named \"%@\".", name))
                return
            }
            // The screens are those the named application has windows on
            let windows = ScreenContent.getWindows().filter { $0.owningApplication?.processID == app.processID }
            let screens = (ScreenContent.availableContent?.displays ?? []).filter { screen in windows.contains { NSIntersectsRect(screen.frame, $0.frame) } }
            guard let screen = screens.first else {
                finishWithError(self, message: String(format: "\"%@\" has no window on screen to record.", name))
                return
            }
            guard screens.count == 1 else {
                AppDelegate.shared.chooseApplication()
                finishWithError(self, message: String(format: "\"%@\" has windows on more than one screen. Choose it in the selector.", name))
                return
            }
            AppDelegate.shared.createCountdownPanel(screen: screen) {
                RecorderController.shared.start(type: .application, display: screen, windows: nil, applications: [app])
            }
            resumeExecution(withResult: nil)
        }
        return nil
    }
}

/// `record window [titled X] [in application Y]`: that window, or the selector. Only windows on screen are
/// looked at, as in the selector: a minimized window or one on another Space delivers no picture.
class selectWindows: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard scriptCanStart(self) else { return nil }
        let title = evaluatedArguments?["title"] as? String
        let appName = evaluatedArguments?["app"] as? String
        suspendExecution()
        ScreenContent.updateAvailableContent { [self] in
            guard scriptCanStart(self) else {
                resumeExecution(withResult: nil)
                return
            }
            closeAllWindow()
            guard title != nil || appName != nil else {
                AppDelegate.shared.chooseWindow()
                resumeExecution(withResult: nil)
                return
            }
            var windows = ScreenContent.getWindows()
            if let title { windows = windows.filter { $0.title == title } }
            if let appName { windows = windows.filter { $0.owningApplication?.applicationName == appName } }
            guard let window = windows.first else {
                let description: String
                switch (title, appName) {
                case let (t?, a?): description = "No window on screen is titled \"\(t)\" in application \"\(a)\"."
                case let (t?, nil): description = "No window on screen is titled \"\(t)\"."
                case let (nil, a?): description = "No window on screen belongs to application \"\(a)\"."
                case (nil, nil): description = "No matching window on screen was found."
                }
                finishWithError(self, message: description)
                return
            }
            guard windows.count == 1 else {
                AppDelegate.shared.chooseWindow()
                let label = title.map { "titled \"\($0)\"" } ?? "in application \"\(appName ?? "")\""
                finishWithError(self, message: "More than one window is \(label). Choose it in the selector.")
                return
            }
            let screens = (ScreenContent.availableContent?.displays ?? []).filter { NSIntersectsRect($0.frame, window.frame) }
            guard let screen = screens.first else {
                finishWithError(self, message: String(format: "The window \"%@\" is on no connected screen.", window.title ?? ""))
                return
            }
            // The countdown is shown where the pointer is when the window is there too
            let countdownScreen = ScreenContent.getSCDisplayWithMouse().flatMap { screens.contains($0) ? $0 : nil } ?? screen
            AppDelegate.shared.createCountdownPanel(screen: countdownScreen) {
                RecorderController.shared.start(type: .window, display: screen, windows: [window], applications: nil)
            }
            resumeExecution(withResult: nil)
        }
        return nil
    }
}

/// `record system audio [with microphone]`: starts at once, without a selector
class recordAudio: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard scriptCanStart(self) else { return nil }
        // The "mic" argument applies to this recording only; the "recordMic" setting is left alone
        let mic = evaluatedArguments?["mic"] as? Bool
        suspendExecution()
        ScreenContent.updateAvailableContent { [self] in
            guard scriptCanStart(self) else {
                resumeExecution(withResult: nil)
                return
            }
            guard let display = ScreenContent.getSCDisplayWithMouse() ?? ScreenContent.availableContent?.displays.first else {
                finishWithError(self, message: "No display to record was found.")
                return
            }
            closeAllWindow()
            RecorderController.shared.start(type: .systemaudio, display: display, windows: nil, applications: nil, recordMic: mic)
            resumeExecution(withResult: nil)
        }
        return nil
    }
}

class stopRecording: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        // Script commands are dispatched on the main thread. A countdown runs before a recording is started, so
        // there is either one to cancel, like its Cancel button does, or a recording to stop.
        if !AppDelegate.shared.cancelCountdown() {
            // Same action as Stop Recording in the status item's menu. It returns at once; a recording that is still starting is
            // stopped as soon as its capture runs.
            withRecorder { $0.stop() }
        }
        return nil
    }
}

/// `mute microphone` and `unmute microphone`: each says what the track is to be, so a script that runs twice does
/// not undo itself. An error when no recording with a microphone track is running.
private func scriptSetMicrophoneMuted(_ muted: Bool, _ command: NSScriptCommand) {
    if withRecorder({ $0.setMicrophoneMuted(muted) }) { return }
    command.scriptErrorNumber = errOSAGeneralError
    command.scriptErrorString = "No recording with a microphone track is running."
}

class muteMicrophone: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        scriptSetMicrophoneMuted(true, self)
        return nil
    }
}

class unmuteMicrophone: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        scriptSetMicrophoneMuted(false, self)
        return nil
    }
}

class setPreferences: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        // Settings are read while a recording starts and runs. One that is only being saved has its own copy.
        if withRecorder({ $0.state == .starting || $0.state == .recording }) {
            scriptErrorNumber = errOSAGeneralError
            scriptErrorString = "Settings cannot be changed while recording."
            return nil
        }

        // Validate all parameters before mutating any setting so an error never leaves a partial update.
        let fps = evaluatedArguments?["fps"] as? Int
        if let fps, fps <= 0 || fps > 240 {
            scriptErrorNumber = errAEParamMissed
            scriptErrorString = "The frame rate must be between 1 and 240; \(fps) was given. No settings were changed."
            return nil
        }

        var validatedQuality: Double?
        if let quality = evaluatedArguments?["quality"] as? Int {
            switch quality {
            case 1: validatedQuality = 0.3
            case 2: validatedQuality = 0.7
            case 3: validatedQuality = 1.0
            default:
                scriptErrorNumber = errAEParamMissed
                scriptErrorString = "The quality must be 1 (low), 2 (medium) or 3 (high); \(quality) was given. No settings were changed."
                return nil
            }
        }

        let micname = evaluatedArguments?["micname"] as? String
        if let micname, micname != "default", !MicSelection.getMicrophone().contains(where: { $0.localizedName == micname }) {
            scriptErrorNumber = errOSAGeneralError
            scriptErrorString = "No connected audio input device is named \"\(micname)\". No settings were changed."
            return nil
        }

        // All arguments are valid: apply them together.
        // highRes is an Int setting: 2 = Retina resolution, 1 = normal
        if let hires = evaluatedArguments?["hires"] as? Bool { AppSettings.highRes = hires ? 2 : 1 }
        if let fps { AppSettings.frameRate = fps }
        if let cursor = evaluatedArguments?["cursor"] as? Bool { AppSettings.showMouse = cursor }
        if let sound = evaluatedArguments?["sound"] as? Bool { AppSettings.recordWinSound = sound }
        if let microphone = evaluatedArguments?["microphone"] as? Bool { AppSettings.recordMic = microphone }
        if let validatedQuality { AppSettings.videoQuality = validatedQuality }
        if let micname { _ = MicSelection.selectMic(named: micname) }
        if let hdr = evaluatedArguments?["hdr"] as? Bool {
            AppSettings.recordHDR = hdr
            if hdr && AppSettings.withAlpha { AppSettings.withAlpha = false }
        }
        return nil
    }
}
