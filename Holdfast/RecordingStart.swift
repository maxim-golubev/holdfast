//
//  RecordingStart.swift
//  Holdfast
//
//  Created by apple on 2024/4/17.
//

import Foundation
import ScreenCaptureKit
import AVFoundation

// Starting a recording in the app: what is checked and decided on the main thread (`start`), then the capture
// source and the writer are created and started (`record`), and what the recorder needs from the app around it
// (`RecorderEnvironment.app`).

/// The recorder, for code that AppKit runs on the main thread without saying so in its types: delegate methods,
/// event monitors, hotkey handlers, script commands. Traps on any other thread.
func withRecorder<T>(_ body: @MainActor (RecorderController) -> T) -> T {
    return MainActor.assumeIsolated { body(RecorderController.shared) }
}

extension RecorderController {
    static let shared = RecorderController(makeQueue: { DispatchQueue(label: "Holdfast.samples.\(UUID().uuidString)") }, environment: .app)

    /// The one way a recording starts: the selectors, the hotkeys, the script commands and the countdown all end
    /// here. It does nothing while a recording is starting or running (`begin`); recordings that were stopped and
    /// are still being saved hold it up for nothing.
    /// `recordMic` overrides the "recordMic" setting for this recording only. `autoStop` is the number of minutes
    /// after which this recording stops by itself (0: never); it is not set anywhere else. `area` is what an area
    /// recording captures, relative to `display`.
    func start(type streamType: StreamType, display: SCDisplay?, windows: [SCWindow]?, applications: [SCRunningApplication]?, fastStart: Bool = false, recordMic micOverride: Bool? = nil, autoStop: Int = 0, area: NSRect? = nil) {
        let needsMicPermission = (micOverride ?? AppSettings.recordMic) && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined
        let needsSystemAudioPermission = RecordingContext.wantsSystemAudio(audioOnly: streamType == .systemaudio, fastStart: fastStart) && SystemAudioPermission.status() == .notDetermined
        let requested = needsMicPermission || needsSystemAudioPermission
        if requested {
            guard beginPermissionRequest() else { return }
        }
        let startNow = { [self] in
            if requested {
                if quitRequested {
                    environment.startAbandoned()
                    endPermissionRequest()
                    return
                }
                endPermissionRequest()
            }
            startAsked(type: streamType, display: display, windows: windows, applications: applications, fastStart: fastStart, recordMic: micOverride, autoStop: autoStop, area: area)
        }
        // The system audio permission the same way, before anything starts: its answer decides whether the system
        // audio comes from a process tap or, without call audio, from the screen capture (`record`)
        let askSystemAudio = { [self] in
            guard !quitRequested, needsSystemAudioPermission,
                  SystemAudioPermission.status() == .notDetermined else { return startNow() }
            SystemAudioPermission.request { granted in
                RecLog.write("System audio permission asked for: \(granted.map { $0 ? "allowed" : "not allowed" } ?? "it cannot be asked for")")
                DispatchQueue.main.async { MainActor.assumeIsolated { startNow() } }
            }
        }
        // A microphone that was switched on without the switch (a script command, the setting written by one) has
        // not been asked for yet. Asked now, before anything starts: a refusal is then the "Microphone Not
        // Available" choice, not a recording whose microphone track stays silent.
        guard needsMicPermission else {
            return askSystemAudio()
        }
        AVCaptureDevice.requestAccess(for: .audio) { _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { askSystemAudio() } }
        }
    }

    /// `start` once the microphone and system audio permissions are known
    private func startAsked(type streamType: StreamType, display: SCDisplay?, windows: [SCWindow]?, applications: [SCRunningApplication]?, fastStart: Bool, recordMic micOverride: Bool?, autoStop: Int, area: NSRect?) {
        guard let session = begin(streamType, autoStop: autoStop) else { return }
        // Every reason not to start ends here, with one alert
        func failToRecord(_ message: String) {
            session.abandonStart()
            UserNotice.showAlertLater(title: "Failed to Record", message: message)
        }

        let store = RecordingFileStore(directory: AppSettings.saveDirectory)
        do {
            try store.prepareForRecording()
        } catch {
            return failToRecord(error.localizedDescription)
        }

        guard let content = ScreenContent.availableContent else {
            return failToRecord("The list of screens and windows is not available. Check the screen recording permission.")
        }
        guard let display = display else { return failToRecord("No display to record was found.") }
        let listedDisplay = content.displays.first(where: { $0 == display })

        var listedWindows: [SCWindow]?
        if let windows = windows {
            listedWindows = content.windows.filter({ windows.contains($0) })
        } else if streamType == .window {
            return failToRecord("No window to record was given.")
        }

        var listedApplications: [SCRunningApplication]?
        if let applications = applications {
            listedApplications = content.applications.filter({ applications.contains($0) })
        } else if streamType == .application {
            return failToRecord("No application to record was given.")
        }

        if streamType == .screenarea && area == nil { return failToRecord("No area to record was given.") }
        guard let screen = listedDisplay ?? ScreenContent.getSCDisplayWithMouse() else {
            return failToRecord("No display to record was found.")
        }
        var target = CaptureTarget(type: streamType, display: screen, areaDisplay: listedDisplay, windows: listedWindows,
                                   applications: listedApplications, area: area)
        if target.type == .screenarea, let area = target.area, let name = screen.nsScreen?.localizedName {
            ScreenContent.saveArea(area, forScreen: name)
        }
        let filter: SCContentFilter
        do {
            filter = try CaptureSource.filter(for: &target, content: content,
                                              includedOwnWindowNumbers: [mousePointer.windowNumber, screenMagnifier.windowNumber])
        } catch {
            return failToRecord(error.localizedDescription)
        }
        // Several windows of which one is left are recorded as a window
        session.streamType = target.type

        let (microphone, problem) = RecorderController.prepareMicCapture(wanted: micOverride ?? AppSettings.recordMic)
        let goOn = { [self] in
            startPrepared(session, filter: filter, target: target, store: store, microphone: microphone, fastStart: fastStart)
        }
        guard let problem = problem else { return goOn() }
        // A recording that was asked to have the microphone never starts without it unnoticed: a microphone that
        // turns up later cannot be added to it. Cancel is the default button. `UserNotice.askAlert` runs on the main
        // run loop without blocking the main queue or the cooperative thread pool; the session stays in `starting`
        // meanwhile, and a Stop or Quit requested during the alert abandons the start once the alert is dismissed.
        let message = problem + " " + "A recording started now has no microphone track, and one cannot be added while it runs. Cancel, connect the microphone and start again, or record without it."
        Task { @MainActor [self] in
            let answer = await UserNotice.askAlert(level: .critical, title: "Microphone Not Available", message: message, button1: "Cancel", button2: "Record Without Microphone")
            guard answer == .alertSecondButtonReturn, !session.hasPendingStop, !quitRequested else {
                session.abandonStart()
                return
            }
            goOn()
        }
    }

    /// The rest of `startAsked`, once it is known whether the recording has a microphone: the files, the writer,
    /// and the capture
    private func startPrepared(_ session: RecordingSession, filter: SCContentFilter, target: CaptureTarget, store: RecordingFileStore,
                               microphone: MicrophoneChoice?, fastStart: Bool) {
        // The output files and the settings this recording keeps until it is finished, whatever changes meanwhile. With
        // the process tap the writer has a track for the backup of the system audio as well.
        let audioOnly = target.type == .systemaudio
        let permission = SystemAudioPermission.status()
        let tap = SystemAudioSelection.usesTap(wanted: RecordingContext.wantsSystemAudio(audioOnly: audioOnly, fastStart: fastStart), permission: permission)
        // No name of a recording that is still being saved, whatever files it has at this moment
        let recording = RecordingContext(audioOnly: audioOnly, recordMic: microphone != nil, fastStart: fastStart, saveDirectory: store.directory, tap: tap,
                                         reserved: basesInUse)
        // Where launch recovery looks for this recording if it is interrupted, also once the save folder is another
        let folders = RecordingFolders.remembering(recording.saveDirectory, in: AppSettings.recordingFolders)
        if folders != AppSettings.recordingFolders { AppSettings.recordingFolders = folders }
        let writer = MovieWriter(recording: recording, micConverter: microphone?.converter)
        session.install(writer)
        if recording.audioOnly {
            do {
                try writer.prepareAudio()
            } catch {
                RecorderController.failStart(session, error: error)
                return
            }
        }
        Task { await RecorderController.record(session, filter: filter, target: target, writer: writer, microphone: microphone, permission: permission) }
    }

    /// A recording that was set up but could not be started: everything created for it is removed, the state goes
    /// back to idle and the user gets one alert.
    private static func failStart(_ session: RecordingSession, error: Error) {
        print("Failed to start the recording: \(error)")
        session.abandonStart()
        UserNotice.showAlertLater(title: "Failed to Record", message: error.localizedDescription)
    }

    /// Decides whether this recording gets a microphone track and which device ScreenCaptureKit captures it from.
    /// Without a microphone, `problem` says why not when one is wanted and cannot be recorded.
    static func prepareMicCapture(wanted: Bool) -> (microphone: MicrophoneChoice?, problem: String?) {
        guard wanted else { return (nil, nil) }
        let access = AVCaptureDevice.authorizationStatus(for: .audio)
        if access == .denied || access == .restricted {
            return (nil, "Holdfast has no permission to use the microphone (System Settings, Privacy & Security, Microphone).")
        }
        guard let defaultMic = AVCaptureDevice.default(for: .audio), let converter = MicConverter() else {
            return (nil, "No microphone was found.")
        }
        // The selection is kept for the recording: MicDevices follows the default input, or goes back to the chosen
        // device when it returns
        let selected = MicSelection.selectedMicID()
        let selectedName = MicSelection.selectedMicName()
        let devices = MicSelection.getMicrophone()
        func device(_ id: String) -> MicDevice {
            return MicDevice(id: id, name: devices.first(where: { $0.uniqueID == id })?.localizedName ?? defaultMic.localizedName)
        }
        let defaultDevice = device(MicDevices.defaultInputUID() ?? defaultMic.uniqueID)
        if selected == "default" {
            return (MicrophoneChoice(converter: converter, selection: selected, selectionName: selectedName, captureDeviceID: nil, active: defaultDevice), nil)
        }
        if devices.contains(where: { $0.uniqueID == selected }) {
            return (MicrophoneChoice(converter: converter, selection: selected, selectionName: selectedName, captureDeviceID: selected, active: device(selected)), nil)
        }
        let body = String(format: "\"%@\" is not connected. Recording with the default microphone \"%@\" instead.", selectedName, defaultDevice.name)
        UserNotice.showNotification(.problem, title: "Microphone Unavailable", body: body, id: "holdfast.microphone.\(UUID().uuidString)")
        return (MicrophoneChoice(converter: converter, selection: selected, selectionName: selectedName, captureDeviceID: nil, active: defaultDevice, unavailableAnnounced: true), nil)
    }

    /// Not on the main thread: creating the stream and starting the capture take their time. `permission` is the
    /// system audio permission the recording's context was made with.
    private nonisolated static func record(_ session: RecordingSession, filter: SCContentFilter, target: CaptureTarget, writer: MovieWriter, microphone: MicrophoneChoice?, permission: TapPermission) async {
        let recording = writer.recording
        let audioOnly = recording.audioOnly
        // Every buffer, the stream's and the tap's, goes to this session
        let deliver: (CaptureSample) -> Void = { session.received($0) }

        let conf = CaptureSource.configuration(for: recording, target: target, filter: filter, microphoneDeviceID: microphone?.captureDeviceID)

        // Check hardware H.264 support before starting taps or creating video files, using an async alert that never
        // blocks Swift Concurrency's cooperative thread pool.
        var usesHEVC = recording.usesHEVC
        if !audioOnly && !usesHEVC && !Encoder.encodesInHardware(kCMVideoCodecType_H264, width: Int32(conf.width), height: Int32(conf.height)) {
            let button = await UserNotice.askAlert(
                level: .critical,
                title: "Encoder Warning",
                message: "This Mac cannot encode H.264 at this resolution in hardware. Recording with the software encoder uses much more of the processor.\n\nUse H.265 instead?",
                button1: "Use H.265",
                button2: "Continue with H.264"
            )
            if button == .alertFirstButtonReturn {
                usesHEVC = true
                await MainActor.run { AppSettings.encoder = .h265 }
            }
        }

        let cancelledEarly = await MainActor.run { session.hasPendingStop || RecorderController.shared.quitRequested }
        if cancelledEarly {
            await session.abandonStart()
            return
        }

        // Prepare the video writer on `session.queue` before starting taps so `MovieWriter` is never mutated
        // concurrently with sample delivery.
        if !audioOnly {
            let useHEVC = usesHEVC
            do {
                try session.queue.sync {
                    try writer.prepareVideo(width: conf.width, height: conf.height, usesHEVC: useHEVC)
                }
            } catch {
                await failStart(session, error: error)
                return
            }
        }

        // System audio from a process tap when it is allowed, which hears FaceTime and phone calls, with the stream's
        // system audio recorded as its backup on a track of its own; from the stream alone otherwise. The tap is
        // global whatever is recorded: a window or application recording has every app's sound, since call audio
        // comes from avconferenced, not from the call's app.
        var systemAudio: SystemAudioSource?
        let route = SystemAudioSelection.choose(wanted: recording.systemAudio, permission: permission) {
            // The injection is nil unless the app was launched with a device test's environment variables
            let source = SystemAudioSource(factory: .coreAudio, sampleQueue: session.queue, injection: TapFailureInjection.launch.whenActive, onSample: deliver)
            try source.start()
            systemAudio = source
        }
        if case .screenCaptureKit(let reason, _) = route {
            RecLog.write("System audio: screen capture, without call audio (\(reason))")
        }
        // Beside the tap, a second one of the process that plays FaceTime and phone calls alone, on a track of its
        // own: screen capture, the tap's backup, never has that audio. It exists for as long as that process has an audio
        // object, and nothing it does can stop the recording.
        var callAudio: CallAudioSource?
        if systemAudio != nil {
            let source = CallAudioSource(factory: .coreAudio, sampleQueue: session.queue, onSample: deliver, onState: { session.callAudioChanged($0) })
            source.start()
            callAudio = source
        }
        // A tap that cannot run at all is also shown where the track warnings are, for the whole recording
        if let warning = SystemAudioSelection.warning(for: route) { await session.showNotice(warning) }

        // The stream hands its buffers to this session and reports its end to it, so neither can reach another recording
        let capture = CaptureSource(filter: filter, configuration: conf, recording: recording, microphone: microphone,
                                    systemAudio: systemAudio, callAudio: callAudio, queue: session.queue, onSample: deliver,
                                    onStop: { [weak session] capture, error in
            let nsError = error as NSError
            let userStopped = nsError.domain == SCStreamErrorDomain && nsError.code == SCStreamError.Code.userStopped.rawValue
            session?.captureEnded(capture, reason: userStopped ? nil : String(format: "The screen capture stopped: %@", error.localizedDescription))
        })
        await session.attach(capture)
        let cancelledBeforeStream = await MainActor.run { session.hasPendingStop || RecorderController.shared.quitRequested }
        if cancelledBeforeStream {
            await session.abandonStart()
            return
        }
        do {
            try capture.addOutputs()
            session.startCapturing()
            try await withTimeout(seconds: 15, message: "Starting the screen capture timed out after 15 seconds.") {
                try await capture.start()
            }
        } catch {
            await failStart(session, error: error)
            return
        }
        session.startMonitor()
        DispatchQueue.main.async {
            // Nothing can have stopped this recording yet: a stop that was asked for while the capture was starting
            // is carried out by enterRecording, after everything it undoes has been set up
            session.enterRecording {
                RecLog.write("Recording started: \(recording.rawURL.lastPathComponent) (\(audioOnly ? "audio only" : "screen"), system audio \(route.name), microphone \(recording.recordMic ? "on" : "off"))")
                // Only for a recording that runs without the tap, once while the app runs
                if let notice = SystemAudioSelection.notice(for: route), SystemAudioSelection.notifies(route, once: SystemAudioSelection.callAudioNotice) {
                    UserNotice.showNotification(.problem, title: SystemAudioSelection.noticeTitle, body: notice, id: "holdfast.callaudio.\(UUID().uuidString)")
                }
                if !audioOnly { AppDelegate.shared.startRecordingMouseMonitor() }
                if recording.preventSleep {
                    // This recording's own, given up at its stop: the save of an earlier recording, which holds
                    // another, neither stands in for it nor releases it
                    let awake = SleepAssertion(reason: "Screen recording in progress")
                    session.whenStopped { awake.release() }
                }
                // The file that is written to all along: in a package, its system audio file
                let file = recording.systemAudioURL ?? recording.rawURL
                let watch = RecordingFileStore(directory: recording.saveDirectory).watch(file: file, onLow: { [weak session] free in
                    let reason = String(format: "The disk is almost full, only %@ is left.", DiskSpace.formatted(free))
                    MainActor.assumeIsolated { session?.stop(earlyReason: reason) }
                }, onDeleted: { [weak session] in
                    RecLog.write("The recording's file was deleted: \(file.path)")
                    MainActor.assumeIsolated {
                        session?.filesDeleted = true
                        session?.stop(earlyReason: "The recording's file was deleted while recording, or the folder it was in was, so nothing of it can be kept. Start a new recording to record the rest.")
                    }
                })
                session.whenStopped { watch.cancel() }
            }
            if recording.recordMic { MicDevices.recordingStarted() }
        }
    }
}

extension RecorderEnvironment {
    /// The app around the recorder: the status item, the windows of a recording, alerts and notifications
    static var app: RecorderEnvironment {
        var app = RecorderEnvironment()
        // The status item reads the recorder itself, whatever it was that changed
        app.statusChanged = { _ in StatusItemController.shared.refresh() }
        app.startRefused = { reason in
            switch reason {
            case .recording:
                break
            case .quitting:
                UserNotice.showAlertLater(title: "Failed to Record", message: "Holdfast is quitting: it quits as soon as what it is saving or recovering is done, and a new recording would end with it. Open Holdfast again to record.")
            }
        }
        app.startAbandoned = { closeAreaOverlay() }
        app.tearDown = {
            // Both also take the mouse highlight and the magnifier off the screen
            AppDelegate.shared.stopAreaSelectorMonitor()
            AppDelegate.shared.stopRecordingMouseMonitor()
            closeAreaOverlay()
        }
        app.keepAwake = {
            let awake = SleepAssertion(reason: "Finishing a recording", display: false)
            return { awake.release() }
        }
        app.save = { session, recording, taken, earlyReason, cancelled in
            await RecordingSaver.save(session, recording: recording, taken: taken, earlyReason: earlyReason, cancelled: cancelled)
        }
        app.notify = { title, body in
            UserNotice.showNotification(.problem, title: title, body: body, id: "holdfast.watchdog.\(UUID().uuidString)")
        }
        app.savePicture = { frame, recording in
            savePicture(of: frame, in: recording?.saveDirectory ?? AppSettings.saveDirectory, hdr: recording?.recordHDR ?? AppSettings.recordHDR)
        }
        app.report = { title, message in UserNotice.reportFailure(title: title, message: message) }
        app.hasPendingAlerts = { UserNotice.hasPendingAlerts }
        app.whenAlertsDismissed = { handler in UserNotice.whenAlertsDismissed(handler) }
        return app
    }

    /// Where Save Frame encodes and writes its pictures, one after the other, away from the sample queue
    private static let pictureQueue = DispatchQueue(label: "Holdfast.savePicture", qos: .utility)
    private static let pictureContext = CIContext()

    /// Saves one frame as a picture in the folder of the recording (the "saveFrame" hotkey), under a name no file
    /// has yet. One that cannot be saved is reported: the user pressed the key to keep that slide. Any thread: the
    /// encoding (several hundred milliseconds for a large display) runs on `pictureQueue`.
    private static func savePicture(of sampleBuffer: CMSampleBuffer, in directory: String, hdr: Bool) {
        guard let imageBuffer = sampleBuffer.imageBuffer else { return }
        pictureQueue.async { writePicture(of: imageBuffer, in: directory, hdr: hdr) }
    }

    private static func writePicture(of imageBuffer: CVImageBuffer, in directory: String, hdr: Bool) {
        let url = RecordingFileStore.freeURL(base: RecordingFileStore(directory: directory).newFrameBase(), label: nil, ending: "png")
        var image = CIImage(cvPixelBuffer: imageBuffer)
        let format: CIFormat
        let colorSpace: CGColorSpace?
        if hdr {
            // Image exposure needs to be increased by one stop to match the original
            image = image.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 1.0])
            format = .RGB10
            colorSpace = CGColorSpace(name: CGColorSpace.itur_2100_PQ)
        } else {
            format = .RGBA8
            colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        }
        do {
            // Encoded in one step from the frame, and written only where no file is
            guard let png = pictureContext.pngRepresentation(of: image, format: format, colorSpace: colorSpace ?? CGColorSpaceCreateDeviceRGB()) else {
                throw RecordingError("The picture could not be encoded.")
            }
            try png.write(to: url, options: .withoutOverwriting)
        } catch {
            print("Failed to save a frame: \(error)")
            UserNotice.showNotification(.problem, title: "Frame Not Saved", body: String(format: "The frame could not be saved as %@: %@", url.path, error.localizedDescription), id: "holdfast.frame.\(UUID().uuidString)")
        }
    }
}
