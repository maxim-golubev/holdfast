//
//  CaptureSource.swift
//  Holdfast
//

import AVFoundation
import ScreenCaptureKit
import Synchronization

/// What a recording captures, as `RecorderController.start` resolved it against the list of screens and windows
struct CaptureTarget {
    /// `.windows` turns into `.window` when the filter is built for a single window
    var type: StreamType
    /// The display that is recorded, or that an application or several windows are recorded on
    let display: SCDisplay
    /// The display the area was selected on, nil when it is not connected any more
    let areaDisplay: SCDisplay?
    let windows: [SCWindow]?
    let applications: [SCRunningApplication]?
    /// The selected area of an area recording, in the coordinates of its screen
    let area: NSRect?
}

/// An audio input device as a recording knows it: by the name it had when it was seen, which is still there to
/// tell the user about it once it has gone
struct MicDevice: Equatable {
    /// `AVCaptureDevice.uniqueID`
    let id: String
    let name: String
}

/// When the stream's microphone output last delivered a buffer, and the last one with a sample other than zero, in
/// uptime nanoseconds (0 for never): noted on the sample queue, read on the main thread to judge a raw microphone
/// (`RawMicCheck`)
final class MicrophoneHeard: Sendable {
    private let buffer = Atomic<UInt64>(0)
    private let sound = Atomic<UInt64>(0)

    /// `peak` is the buffer's largest sample, 0 for exact zeros
    func note(peak: Float) {
        let now = DispatchTime.now().uptimeNanoseconds
        buffer.store(now, ordering: .relaxed)
        if peak > 0 { sound.store(now, ordering: .relaxed) }
    }

    var latest: (buffer: UInt64, sound: UInt64) {
        return (buffer.load(ordering: .relaxed), sound.load(ordering: .relaxed))
    }
}

/// The microphone of a recording, decided when it starts (`prepareMicCapture`)
struct MicrophoneChoice {
    let converter: MicConverter
    /// The setting the recording was started with: a device's uniqueID, or "default"
    let selection: String
    /// What that setting was called then: the device's name, or "default"
    let selectionName: String
    /// The device ScreenCaptureKit is asked to capture, nil for the system default input
    let captureDeviceID: String?
    /// The device the microphone is captured from at the start
    let active: MicDevice
    /// Whether unavailability of `selection` was already announced when the recording started
    let unavailableAnnounced: Bool

    init(converter: MicConverter, selection: String, selectionName: String, captureDeviceID: String?, active: MicDevice, unavailableAnnounced: Bool = false) {
        self.converter = converter
        self.selection = selection
        self.selectionName = selectionName
        self.captureDeviceID = captureDeviceID
        self.active = active
        self.unavailableAnnounced = unavailableAnnounced
    }
}

/// The capture of one recording: what ScreenCaptureKit captures (`filter(for:content:)`), how
/// (`configuration(for:target:filter:microphoneDeviceID:)`), the stream with its delegate and outputs,
/// and the process tap that records the system audio when it is used (`systemAudio`). The stream captures system
/// audio whenever the recording has it: as the system audio without the tap, as its backup with it
/// (`streamAudioIsBackup`). Screen, system audio, its backup and microphone are all handed on as `CaptureSample`s on
/// the queue it was given.
///
/// One is created for every recording, and its threads are these. `RecorderController.record` creates it, adds its
/// outputs and starts it off the main thread while the session is `starting`. The main thread stops it, releases its
/// stream and reconfigures it (`applyConfiguration`, from `MicDevices`, which may happen while it starts). Buffers
/// arrive on the sample queue, `didStopWithError` on a queue of the stream's. The main thread leaves the stream to
/// `record` while the session is `starting`: `captureEnded` does not release it then, a stop is only remembered,
/// and `abandonStart` releases it once the start has failed.
final class CaptureSource: NSObject, SCStreamDelegate, SCStreamOutput, RecordingCapture {
    /// The configuration the stream was started with, kept to update it when the microphone changes
    let configuration: SCStreamConfiguration
    let recordsMic: Bool
    /// The microphone setting this recording was started with: a device's uniqueID, or "default", and its name
    /// then. The setting itself may be changed while the recording runs; this recording keeps its own.
    let micSelection: String
    let micSelectionName: String
    /// The device the microphone is being captured from. `MicSwitchController` updates it after a switch succeeds.
    var micActiveDevice: MicDevice?
    /// The raw microphone the stream captures `micActiveDevice` through, without macOS's noise suppression; nil while
    /// it captures the device itself. Updated only after `applyConfiguration` succeeds and removed once no longer used.
    var rawMic: RawMic?
    /// Every raw microphone created for this recording that has not yet been removed (including one the stream is
    /// still switching away from or settling). `stop` and `releaseStream` destroy every remaining one so none can leak.
    private(set) var liveRawMics = [RawMic]()
    /// What the microphone output delivers, for `MicSwitchController` to judge the raw microphone by
    let microphoneHeard = MicrophoneHeard()
    /// Per-recording microphone switching and `RawMic` watchdog state. Main thread only.
    let micSwitch: MicSwitchController

    private enum Lifecycle {
        case idle
        case starting
        case running
        case endedBySystem
        case stopped
        case released
    }

    private struct StreamState {
        var lifecycle: Lifecycle = .idle
        var stream: SCStream?
        var systemAudio: SystemAudioSource?
        var callAudio: CallAudioSource?
    }

    /// Synchronizes `SCStream` and tap ownership across `addOutputs`, `start`, `stop`, `releaseStream`,
    /// `applyConfiguration`, `didStopWithError`, and `currentTapGeneration` so no timeout race can leak a live stream.
    private let state: Mutex<StreamState>
    /// Whether this recording captures system audio
    private let recordsSystemAudio: Bool
    /// Whether the stream's system audio is the backup of the tap's (`CaptureSample.Kind.backupAudio`)
    private let streamAudioIsBackup: Bool
    private let queue: DispatchQueue
    private let onSample: (CaptureSample) -> Void
    private let onStop: (CaptureSource, Error) -> Void

    /// `onSample` gets every buffer of every output, on `queue`; `systemAudio` is the running tap and `callAudio` the
    /// call tap's source beside it (both nil without the tap; neither has a default, so a caller cannot leave one
    /// out unnoticed), which hand their buffers to the same `onSample`. The stream's system audio is handed on as the backup when the recording has a
    /// track for it (`RecordingContext.systemAudioBackup`). `onStop` is called, on a queue of the stream's, when the
    /// stream ends without having been asked to.
    init(filter: SCContentFilter, configuration: SCStreamConfiguration, recording: RecordingContext, microphone: MicrophoneChoice?,
         systemAudio: SystemAudioSource?, callAudio: CallAudioSource?, queue: DispatchQueue, onSample: @escaping (CaptureSample) -> Void,
         onStop: @escaping (CaptureSource, Error) -> Void) {
        self.configuration = configuration
        self.state = Mutex(StreamState(lifecycle: .idle, stream: nil, systemAudio: systemAudio, callAudio: callAudio))
        self.recordsSystemAudio = recording.systemAudio
        self.streamAudioIsBackup = recording.systemAudioBackup
        self.recordsMic = recording.recordMic
        self.micSelection = microphone?.selection ?? "default"
        self.micSelectionName = microphone?.selectionName ?? "default"
        self.micActiveDevice = microphone?.active
        self.micSwitch = MicSwitchController(selection: microphone?.selection ?? "default",
                                             activeDeviceID: microphone?.active.id,
                                             currentCaptureDeviceID: configuration.microphoneCaptureDeviceID,
                                             unavailableAnnounced: microphone?.unavailableAnnounced ?? false)
        self.queue = queue
        self.onSample = onSample
        self.onStop = onStop
        super.init()
        self.micSwitch.attach(self)
        let created = SCStream(filter: filter, configuration: configuration, delegate: self)
        self.state.withLock { $0.stream = created }
    }

    /// Records a newly created `RawMic` so `stop` / `releaseStream` always destroy it even if a switch is in flight
    func trackRawMic(_ raw: RawMic) {
        if !liveRawMics.contains(where: { $0 === raw }) {
            liveRawMics.append(raw)
        }
    }

    /// Destroys `raw` and drops it from `liveRawMics` once the stream no longer uses it
    func removeRawMic(_ raw: RawMic) {
        liveRawMics.removeAll(where: { $0 === raw })
        raw.remove()
    }

    // MARK: - What is captured

    /// The content filter for `target`. Throws when what was selected is not there. Main thread.
    ///
    /// The filters list windows of `content`, which was fetched before the start. "Leave Holdfast's Own Windows
    /// Out" therefore leaves out the app, not a list of its windows: a window it opens during the recording (an
    /// alert, a player) is left out too. Of an app that is excluded or not included, a window listed as an exception
    /// is shown, which is how the cursor highlight and the magnifier (`includedOwnWindowNumbers`) stay in the picture.
    static func filter(for target: inout CaptureTarget, content: SCShareableContent, includedOwnWindowNumbers: [Int] = []) throws -> SCContentFilter {
        let screen = target.display
        let ownApp = content.applications.first(where: { $0.bundleIdentifier == Bundle.main.bundleIdentifier })
        // Holdfast's windows that are drawn to be recorded (cursor highlight, magnifier), by window number
        let ownRecordingWindows = includedOwnWindowNumbers.isEmpty ? [] : content.windows.filter { includedOwnWindowNumbers.contains(Int($0.windowID)) }
        let dockApp = content.applications.first(where: { $0.bundleIdentifier.description == "com.apple.dock" })
        let wallpaper = content.windows.filter({
            guard let title = $0.title else { return false }
            return $0.owningApplication?.bundleIdentifier == "com.apple.dock" && title != "LPSpringboard" && title != "Dock"
        })
        // The Dock's own window, untitled or titled "Dock". The owner first: an untitled window of any other app is
        // not the Dock's, and leaving it out of an application recording drops that app's menus and popovers.
        let dockWindow = content.windows.filter({
            $0.owningApplication?.bundleIdentifier == "com.apple.dock" && ($0.title == nil || $0.title == "Dock")
        })
        let desktopFiles = content.windows.filter({
            $0.owningApplication?.bundleIdentifier == "com.apple.finder"
            && $0.title == "" && $0.frame == screen.frame })
        let controlCenterApps = content.applications.filter({ $0.bundleIdentifier == "com.apple.controlcenter" })
        let appBlackList = AppSettings.hiddenApps.map({ $0.bundleID })
        let excludedApps = content.applications.filter({ appBlackList.contains($0.bundleIdentifier) })

        switch target.type {
        case .window, .windows:
            guard var included = target.windows else { throw RecordingError("There is nothing to record.") }
            if included.count > 1 {
                included += ownRecordingWindows
                if dockApp != nil { included += wallpaper }
                let filter = SCContentFilter(display: screen, including: included)
                filter.includeMenuBar = AppSettings.includeMenuBar
                return filter
            } else if let only = included.first {
                target.type = .window
                return SCContentFilter(desktopIndependentWindow: only)
            } else {
                throw RecordingError("The window to record is not there any more.")
            }
        case .screen, .screenarea:
            var excluded = excludedApps
            var except = [SCWindow]()
            if AppSettings.hideCCenter { excluded += controlCenterApps }
            if AppSettings.hideSelf, let ownApp = ownApp {
                excluded.append(ownApp)
                except += ownRecordingWindows
            }
            // Exceptions of an app that is not excluded are hidden. Of an excluded Finder they would be shown,
            // and its desktop files are left out with it.
            if AppSettings.hideDesktopFiles && !excluded.contains(where: { $0.bundleIdentifier == "com.apple.finder" }) {
                except += desktopFiles
            }
            let filter = SCContentFilter(display: screen, excludingApplications: excluded, exceptingWindows: except)
            filter.includeMenuBar = AppSettings.includeMenuBar
            return filter
        case .application:
            // Without one the filter would hold only the Dock and Holdfast: a recording of the wallpaper
            guard var included = target.applications, !included.isEmpty else {
                throw RecordingError("The application to record is not running any more.")
            }
            var except = [SCWindow]()
            if AppSettings.hideSelf {
                // Holdfast is not included: exceptions of an app that is not included are shown
                except += ownRecordingWindows
            } else if let ownApp = ownApp, !included.contains(ownApp) {
                included.append(ownApp)
            }
            // Exceptions of an included app are hidden
            let withFinder = included.map{ $0.bundleIdentifier }.contains("com.apple.finder")
            if withFinder && AppSettings.hideDesktopFiles { except += desktopFiles }
            if let dock = dockApp { included.append(dock); except += dockWindow }
            let filter = SCContentFilter(display: screen, including: included, exceptingWindows: except)
            filter.includeMenuBar = AppSettings.includeMenuBar
            return filter
        case .systemaudio:
            // ScreenCaptureKit delivers audio only with a stream of a display
            return SCContentFilter(display: screen, excludingApplications: [], exceptingWindows: [])
        }
    }

    /// The stream configuration of `recording`: picture size and format, system audio, microphone and frame rate.
    /// `microphoneDeviceID` is the device to capture, nil for the system default input. The stream records
    /// system audio whenever the recording has it, as the backup of the process tap or alone.
    static func configuration(for recording: RecordingContext, target: CaptureTarget, filter: SCContentFilter, microphoneDeviceID: String?) -> SCStreamConfiguration {
        let audioOnly = recording.audioOnly
        // HDR uses the local display preset; see https://developer.apple.com/videos/play/wwdc2024/10088/?time=191 for the canonical display alternative
        let conf = recording.recordHDR ? SCStreamConfiguration(preset: .captureHDRStreamLocalDisplay) : SCStreamConfiguration()
        conf.width = 2
        conf.height = 2

        if !audioOnly {
            conf.width = Int(filter.contentRect.width) * (AppSettings.recordsPixels ? Int(filter.pointPixelScale) : 1)
            conf.height = Int(filter.contentRect.height) * (AppSettings.recordsPixels ? Int(filter.pointPixelScale) : 1)

            conf.showsCursor = AppSettings.showMouse
            if !recording.recordHDR {
                conf.pixelFormat = kCVPixelFormatType_32BGRA
                conf.colorSpaceName = CGColorSpace.sRGB
            } else {
                // For recording HDR in a BT2020 PQ container. 4:2:0 formats bleed colour at edges, so the
                // preset's pixel format is kept.
                conf.colorSpaceName = CGColorSpace.itur_2100_PQ
                // Not more than 8 (https://developer.apple.com/documentation/screencapturekit/scstreamconfiguration/queuedepth);
                // a lower depth stutters more
                conf.queueDepth = 8
            }
        }

        conf.capturesAudio = recording.systemAudio
        // Like the tap, which leaves Holdfast's own process out
        conf.excludesCurrentProcessAudio = true
        conf.sampleRate = 48000
        conf.channelCount = 2
        // The microphone is captured by ScreenCaptureKit as well. A nil device ID means the system default input.
        conf.captureMicrophone = recording.recordMic
        conf.microphoneCaptureDeviceID = microphoneDeviceID

        // Always an explicit interval: a timescale of 0 is not a valid time, and leaving the stream unthrottled
        // (an interval of 0, or one as short as 1/Int32.max s) delivers frames at the display's rate whatever the
        // setting says. An audio-only stream writes no frames, so it gets one a second at most.
        let fps = AppSettings.captureFrameRate
        conf.minimumFrameInterval = audioOnly ? CMTime(value: 1, timescale: 1) : CMTime(value: 1, timescale: CMTimeScale(fps))

        if target.type == .screenarea {
            if let nsRect = target.area, let display = target.areaDisplay {
                let newY = display.frame.height - nsRect.size.height - nsRect.origin.y
                conf.sourceRect = CGRect(x: nsRect.origin.x, y: newY, width: nsRect.size.width, height: nsRect.size.height)
                conf.width = Int(conf.sourceRect.width) * (AppSettings.recordsPixels ? Int(filter.pointPixelScale) : 1)
                conf.height = Int(conf.sourceRect.height) * (AppSettings.recordsPixels ? Int(filter.pointPixelScale) : 1)
            }
        }
        if !audioOnly, conf.width >= 1, conf.height >= 1 {
            conf.width = max(2, conf.width & ~1)
            conf.height = max(2, conf.height & ~1)
        }
        return conf
    }

    // MARK: - The stream

    /// Every output is delivered on the same serial queue, so the writer is never used concurrently
    func addOutputs() throws {
        let stream = state.withLock { s -> SCStream? in
            guard s.lifecycle == .idle else { return nil }
            return s.stream
        }
        guard let stream else { return }
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if recordsSystemAudio { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue) }
        if recordsMic { try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue) }
    }

    func start() async throws {
        let stream = state.withLock { s -> SCStream? in
            guard s.lifecycle == .idle, let active = s.stream else { return nil }
            s.lifecycle = .starting
            return active
        }
        guard let stream else { throw RecordingError("The screen capture is not available any more.") }
        do {
            try await stream.startCapture()
        } catch {
            state.withLock { s in
                if s.lifecycle == .starting {
                    s.lifecycle = .stopped
                    s.stream = nil
                }
            }
            throw error
        }
        let needsStop = state.withLock { s -> Bool in
            if s.lifecycle == .starting {
                s.lifecycle = .running
                return false
            }
            return s.lifecycle == .released || s.lifecycle == .stopped
        }
        if needsStop {
            try? await stream.stopCapture()
        }
    }

    /// `done` is called, on any thread, when the taps and the stream have stopped delivering buffers. The taps and
    /// stream stop concurrently so a stalled Core Audio tap cannot block `SCStream.stopCapture`, and every tracked
    /// raw microphone is removed once the stream stops (or immediately if the stream is already gone).
    func stop(_ done: @escaping (Error?) -> Void) {
        let (stream, systemAudio, callAudio) = state.withLock { s -> (SCStream?, SystemAudioSource?, CallAudioSource?) in
            let activeStream = (s.lifecycle == .running) ? s.stream : nil
            let sys = s.systemAudio
            let call = s.callAudio
            s.lifecycle = .stopped
            s.stream = nil
            s.systemAudio = nil
            s.callAudio = nil
            return (activeStream, sys, call)
        }
        self.rawMic = nil
        let rawMics = self.liveRawMics
        self.liveRawMics = []
        micSwitch.stop()

        let group = DispatchGroup()
        let errorLock = NSLock()
        var streamError: Error?

        if let tap = systemAudio {
            group.enter()
            tap.stop { group.leave() }
        }
        if let callAudio {
            group.enter()
            callAudio.stop { group.leave() }
        }
        if let stream {
            group.enter()
            stream.stopCapture { error in
                rawMics.forEach { $0.remove() }
                if let error {
                    errorLock.lock()
                    streamError = error
                    errorLock.unlock()
                }
                group.leave()
                // The stream lives until it has stopped
                withExtendedLifetime(stream) {}
            }
        } else {
            rawMics.forEach { $0.remove() }
        }
        group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
            errorLock.lock()
            let error = streamError
            errorLock.unlock()
            done(error)
        }
    }

    var currentTapGeneration: Int? {
        state.withLock { $0.systemAudio }?.currentGeneration
    }

    func rebuildDeafTap() {
        rebuildDeafTap(generation: nil)
    }

    func rebuildDeafTap(generation: Int?) {
        state.withLock { $0.systemAudio }?.rebuildDeaf(generation: generation)
    }

    func tapHeardAgain() {
        state.withLock { $0.systemAudio }?.heardAgain()
    }

    /// Gives up a stream that was never started, timed out during start, or stopped by itself, so the stream and this
    /// object do not keep each other. If `start()` already transitioned to `.running` just before `releaseStream()`
    /// ran, `releaseStream()` stops it here; if `start()` is still in flight, `start()` sees `.released` and stops it
    /// as soon as `startCapture()` returns. The taps and any raw microphones are torn down with it.
    func releaseStream() {
        let (streamToStop, systemAudio, callAudio) = state.withLock { s -> (SCStream?, SystemAudioSource?, CallAudioSource?) in
            let activeStream = (s.lifecycle == .running) ? s.stream : nil
            let sys = s.systemAudio
            let call = s.callAudio
            s.lifecycle = .released
            s.stream = nil
            s.systemAudio = nil
            s.callAudio = nil
            return (activeStream, sys, call)
        }
        systemAudio?.stop()
        callAudio?.stop()
        rawMic = nil
        let rawMics = liveRawMics
        liveRawMics = []
        micSwitch.stop()
        if let streamToStop {
            streamToStop.stopCapture { _ in
                rawMics.forEach { $0.remove() }
                withExtendedLifetime(streamToStop) {}
            }
        } else {
            rawMics.forEach { $0.remove() }
        }
    }

    /// Tells the stream about a change made to `configuration`, which is how the microphone device is switched
    func applyConfiguration(_ done: @escaping (Error?) -> Void) {
        let stream = state.withLock { s -> SCStream? in
            guard s.lifecycle == .idle || s.lifecycle == .starting || s.lifecycle == .running else { return nil }
            return s.stream
        }
        guard let stream else {
            return done(RecordingError("The screen capture stream is no longer active."))
        }
        stream.updateConfiguration(configuration, completionHandler: done)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        // The host clock, which the buffers' timestamps are on
        let arrival = CMClockGetHostTimeClock().time
        var pts = sampleBuffer.presentationTimeStamp
        let kind: CaptureSample.Kind
        switch outputType {
        case .screen:
            var complete = false
            if let attachments = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
               let statusRawValue = attachments[SCStreamFrameInfo.status] as? Int {
                complete = SCFrameStatus(rawValue: statusRawValue) == .complete
            }
            kind = .screen(complete: complete)
        case .audio:
            kind = streamAudioIsBackup ? .backupAudio : .audio
        case .microphone:
            kind = .microphone
            microphoneHeard.note(peak: MovieWriter.peak(of: sampleBuffer))
            // Rescue only missing/non-numeric timestamps; ArrivalCheck (MovieWriter) and LateRun (MicConverter)
            // handle valid timestamps ahead or behind arrival so a draining backlog is dropped instead of spliced live.
            if !pts.isNumeric {
                let duration = sampleBuffer.duration
                pts = duration.isNumeric && duration > .zero ? CMTimeSubtract(arrival, duration) : arrival
            }
        @unknown default:
            // An output type this version does not know is not recorded
            return
        }
        onSample(CaptureSample(kind: kind, buffer: sampleBuffer, pts: pts, arrival: arrival))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        state.withLock { s in
            if s.lifecycle == .idle || s.lifecycle == .starting || s.lifecycle == .running {
                s.lifecycle = .endedBySystem
                s.stream = nil
            }
        }
        RecLog.write("The capture stream stopped: \(error.localizedDescription)")
        onStop(self, error)
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        return deviceDescription[NSDeviceDescriptionKey(rawValue: "NSScreenNumber")] as? CGDirectDisplayID
    }
    var isMainScreen: Bool {
        guard let id = self.displayID else { return false }
        return (CGDisplayIsMain(id) == 1)
    }
}

extension SCDisplay {
    var nsScreen: NSScreen? {
        return NSScreen.screens.first(where: { $0.displayID == self.displayID })
    }
}
