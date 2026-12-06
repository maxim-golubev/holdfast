//
//  MicDevices.swift
//  Holdfast
//

import AppKit
import AVFoundation
import CoreAudio
import Synchronization

/// Which microphone is recorded: the setting, and the devices it can name
enum MicSelection {
    static func performMicCheck() async {
        guard AppSettings.recordMic else { return }
        if await AVCaptureDevice.requestAccess(for: .audio) { return }

        AppSettings.recordMic = false
        UserNotice.onMainRunLoop {
            let alert = createAlert(title: "Permission Required",
                                                       message: "Holdfast needs permission to record your microphone. Allow it in System Settings, then switch Record Microphone on again.",
                                                       button1: "Open System Settings",
                                                       button2: "Cancel")
            if alert.runInFront() == .alertFirstButtonReturn {
                UserNotice.openPrivacySettings("Privacy_Microphone")
            }
        }
    }
    
    static func getMicrophone() -> [AVCaptureDevice] {
        let discoverySession = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified)
        // Holdfast's own system audio tap is an input device inside this process while a recording runs, and its raw
        // microphone one that every app sees
        return discoverySession.devices.filter({ !$0.localizedName.contains("CADefaultDeviceAggregate") && $0.localizedName != SystemAudioTap.deviceName
                                                 && !RawMic.isRawMic(uniqueID: $0.uniqueID) })
    }
    
    /// The chosen microphone: an AVCaptureDevice uniqueID, or "default" to follow the system default input.
    /// A selection is kept while its device is not connected.
    ///
    /// Earlier versions stored the device's name under "micDevice". That is converted the first time this is read;
    /// if the device is absent then, its name stands in for the ID until the device is seen again.
    static func selectedMicID() -> String {
        let mics = getMicrophone()
        if let id = AppSettings.storedMicDeviceID {
            if id != "default", !mics.contains(where: { $0.uniqueID == id }), let device = mics.first(where: { $0.localizedName == id }) {
                AppSettings.micDeviceID = device.uniqueID
                return device.uniqueID
            }
            return id
        }
        let name = AppSettings.micName
        let id = name == "default" ? name : (mics.first(where: { $0.localizedName == name })?.uniqueID ?? name)
        AppSettings.micDeviceID = id
        return id
    }
    
    /// Name of the chosen microphone for display, kept under "micDevice" so that it is known while the device is absent
    static func selectedMicName() -> String {
        let id = selectedMicID()
        if let device = getMicrophone().first(where: { $0.uniqueID == id }) { return device.localizedName }
        let name = AppSettings.micName
        return name == "default" ? id : name
    }
    
    /// Selects a microphone by name, or the system default for "default". Returns false when there is no such device.
    static func selectMic(named name: String) -> Bool {
        if name == "default" {
            AppSettings.micDeviceID = "default"
        } else if let device = getMicrophone().first(where: { $0.localizedName == name }) {
            AppSettings.micDeviceID = device.uniqueID
        } else {
            return false
        }
        AppSettings.micName = name
        return true
    }
}

/// Follows the audio input devices while a recording has a microphone track: when the system default input changes
/// (recording the default microphone) or the chosen device disappears or comes back, the stream is told to capture
/// from the device that should be used now. Main thread only.
enum MicDevices {
    private static var watching = false
    /// The check that is waiting. It belongs to no recording: a device change is also followed when it arrives just
    /// before the capture exists, and the check then finds the recording that has started in the meantime.
    private static var pending: DispatchWorkItem?
    /// How often a switch the stream refused is tried again before the next device change
    private static var retriesLeft = 0
    /// Serializes `SCStream.updateConfiguration` calls so overlapping switches never race or leak `RawMic`s
    private static var inFlight = false
    /// Set when a device change or retry arrives while an `applyConfiguration` call is already in flight
    private static var needsFollowUp = false
    private static var followUpAnnounce = false

    /// The capture of the recording in progress (only while actively `.recording`, never while `.starting`)
    private static func currentCapture() -> CaptureSource? {
        return MainActor.assumeIsolated {
            guard let session = RecorderController.shared.session, session.state == .recording else { return nil }
            return session.capture as? CaptureSource
        }
    }

    private static func isRecordingPaused() -> Bool {
        return MainActor.assumeIsolated { RecorderController.shared.session?.isPaused ?? false }
    }

    private static func isOwnDevice(uid: String, device: AudioObjectID) -> Bool {
        if RawMic.isRawMic(uniqueID: uid) { return true }
        if RawMic.name(of: device) == SystemAudioTap.deviceName { return true }
        return false
    }

    /// UID of the system default input device, which is what `AVCaptureDevice.uniqueID` holds for audio devices.
    /// Excludes Holdfast's own `RawMic` aggregates and `SystemAudioTap` device so selecting `"<Mic> (Holdfast)"`
    /// in System Settings cannot trigger a self-destruction loop.
    static func defaultInputUID() -> String? {
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        if AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
           device != AudioDeviceID(kAudioObjectUnknown),
           let uid = RawMic.uid(of: device) {
            if !isOwnDevice(uid: uid, device: device) {
                return uid
            }
            // If the user selected our active RawMic aggregate as system default, stay on its source microphone
            if let activeRaw = currentCapture()?.rawMic, activeRaw.uid == uid {
                return activeRaw.source.id
            }
        }
        if let avDefault = AVCaptureDevice.default(for: .audio),
           !RawMic.isRawMic(uniqueID: avDefault.uniqueID),
           avDefault.localizedName != SystemAudioTap.deviceName {
            return avDefault.uniqueID
        }
        return MicSelection.getMicrophone().first?.uniqueID
    }

    /// Installs the listeners, once, when the app launches: a change while the first recording starts must reach it
    /// too. They stay for the life of the app and do nothing while no microphone is being recorded.
    static func watch() {
        guard !watching else { return }
        watching = true
        for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices] {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main) { _, _ in
                // A device change comes as a burst of notifications, and the device list lags a little behind them
                retriesLeft = 3
                schedule(after: 0.7, announce: true)
            }
            if status != noErr { RecLog.write("Microphone devices cannot be watched (selector \(selector), error \(status)): a device change will not reach a recording") }
        }
    }

    /// A recording with a microphone has entered `recording`. What its capture was set up with at the start
    /// (`prepareMicCapture`) is checked against the devices now, so a change while it was starting is followed even
    /// when no listener's check falls after it. A check that is waiting already finds this recording by itself.
    static func recordingStarted() {
        guard pending == nil else { return }
        retriesLeft = 3
        schedule(after: 0, announce: true)
    }

    private static func schedule(after delay: Double, announce: Bool) {
        pending?.cancel()
        let work = DispatchWorkItem {
            // Runs only while it is the one waiting: a later one cancels it
            pending = nil
            followDevices(announce: announce)
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private static func finishInFlight(fallbackDelay: Double? = nil) {
        inFlight = false
        if needsFollowUp {
            let announce = followUpAnnounce
            needsFollowUp = false
            followUpAnnounce = false
            schedule(after: 0.2, announce: announce)
        } else if let delay = fallbackDelay, retriesLeft > 0 {
            retriesLeft -= 1
            schedule(after: delay, announce: false)
        }
    }

    private static func followDevices(announce: Bool) {
        if inFlight {
            needsFollowUp = true
            followUpAnnounce = followUpAnnounce || announce
            return
        }
        guard let capture = currentCapture(), capture.recordsMic else { return }
        // Clear any previously failed or retried device that has physically disconnected so reconnecting tries raw capture again
        if !capture.rawMicFailedUIDs.isEmpty {
            capture.rawMicFailedUIDs = capture.rawMicFailedUIDs.filter { RawMic.device(uid: $0) != nil }
        }
        if !capture.rawMicRetriedUIDs.isEmpty {
            capture.rawMicRetriedUIDs = capture.rawMicRetriedUIDs.filter { RawMic.device(uid: $0) != nil }
        }
        let conf = capture.configuration
        let devices = MicSelection.getMicrophone()
        let selection = capture.micSelection
        let selectedIsPresent = selection != "default" && devices.contains(where: { $0.uniqueID == selection })
        if selectedIsPresent { capture.unavailableAnnounced = false }
        guard let wantedID = selectedIsPresent ? selection : defaultInputUID() else { return }
        let avDevice = devices.first(where: { $0.uniqueID == wantedID })
        let previous = capture.micActiveDevice
        let previousRaw = capture.rawMic
        // Without macOS's noise suppression wherever it can be left out: an Apple/Beats Bluetooth microphone is
        // captured through a raw microphone, unless it has failed for that device in this recording
        let suppression = capture.rawMicFailedUIDs.contains(wantedID) ? nil : RawMic.suppression(ofDeviceUID: wantedID)
        let targetCaptureNeedsBinding = suppression == nil && avDevice != nil && conf.microphoneCaptureDeviceID != wantedID
        guard wantedID != previous?.id || (suppression != nil) != (previousRaw != nil) || targetCaptureNeedsBinding else {
            // If AVCaptureDevice hasn't enumerated this newly-connected device yet, check again shortly
            if avDevice == nil && previousRaw == nil && retriesLeft > 0 {
                retriesLeft -= 1
                schedule(after: 1.0, announce: false)
            }
            return
        }
        // Fall back to Core Audio's human-readable device name when AVCaptureDevice hasn't enumerated a new device yet
        let resolvedName = avDevice?.localizedName ?? RawMic.name(ofDeviceUID: wantedID) ?? wantedID
        let wanted = MicDevice(id: wantedID, name: resolvedName)
        let wantedName = wanted.name
        var raw: RawMic?
        if let suppression {
            do {
                let created = try RawMic.create(for: wanted, leavingOut: suppression)
                capture.trackRawMic(created)
                raw = created
            } catch {
                RecLog.write("Microphone: \"\(wantedName)\" is recorded with macOS's noise suppression: \(error.localizedDescription)")
                capture.rawMicFailedUIDs.insert(wantedID)
                return followDevices(announce: announce)
            }
        }
        if wantedID != previous?.id {
            RecLog.write("Microphone switch: from \"\(previous?.name ?? "none")\" to \"\(wantedName)\" (\(selection == "default" ? "the default input changed" : (selectedIsPresent ? "the chosen microphone is back" : "the chosen microphone is gone")))")
        }
        // A default input that is not among the capture devices yet is left to the system to pick
        let previousCaptureID = conf.microphoneCaptureDeviceID
        conf.microphoneCaptureDeviceID = raw?.uid ?? (avDevice != nil ? wantedID : nil)
        capture.micActiveDevice = wanted
        capture.rawMic = raw
        if announce && selection != "default" && !selectedIsPresent && !capture.unavailableAnnounced {
            capture.unavailableAnnounced = true
            // The microphone this recording was started with, whatever the setting says now
            let body = String(format: "\"%@\" is not connected any more. Recording continues with the default microphone \"%@\".", capture.micSelectionName, wantedName)
            UserNotice.showNotification(.problem, title: "Microphone Unavailable", body: body, id: "holdfast.microphone.\(UUID().uuidString)")
        }
        let how = raw == nil ? "" : " without macOS's noise suppression"
        inFlight = true
        capture.applyConfiguration { error in
            DispatchQueue.main.async {
                guard let error = error else {
                    RecLog.write("Microphone switch: now capturing \"\(wantedName)\"\(how)")
                    // Only remove the old raw microphone if this recording is still active; if it stopped while
                    // switching, `CaptureSource.stop` owns tearing down every tracked raw microphone after stopCapture.
                    if currentCapture() === capture {
                        if let previousRaw, capture.rawMic !== previousRaw { capture.removeRawMic(previousRaw) }
                        if let raw, capture.rawMic === raw {
                            capture.rawMicRetriedUIDs.remove(wantedID)
                            watch(raw, of: capture)
                        }
                        let needsEnumFollowUp = (avDevice == nil && raw == nil) ? 1.0 : nil
                        finishInFlight(fallbackDelay: needsEnumFollowUp)
                    } else {
                        finishInFlight()
                    }
                    return
                }
                RecLog.write("Microphone switch to \"\(wantedName)\"\(how) failed: \(error.localizedDescription)")
                guard currentCapture() === capture, capture.micActiveDevice == wanted, capture.rawMic === raw else {
                    finishInFlight()
                    return
                }
                capture.micActiveDevice = previous
                capture.rawMic = previousRaw
                conf.microphoneCaptureDeviceID = previousCaptureID
                var retryDelay: Double = 2.0
                if let raw {
                    capture.removeRawMic(raw)
                    if !capture.rawMicRetriedUIDs.contains(wantedID) {
                        // replayd discovers new public Core Audio devices asynchronously: retry once after a short settle.
                        // Tracked per device on `capture` (never reset by Core Audio notifications from our own aggregate).
                        capture.rawMicRetriedUIDs.insert(wantedID)
                        retryDelay = 1.0
                        RecLog.write("Microphone: retrying raw microphone for \"\(wantedName)\" after Core Audio settles")
                    } else {
                        capture.rawMicFailedUIDs.insert(wantedID)
                        retryDelay = 0.5
                    }
                }
                finishInFlight(fallbackDelay: retryDelay)
            }
        }
    }

    /// The check of the raw microphone the current recording captures through, every 0.5 s
    private static var rawMicCheck: DispatchSourceTimer?
    private static weak var watchedCapture: CaptureSource?

    /// Stops the raw-microphone watchdog timer when a recording stops or its stream is released
    static func stopWatching(for capture: CaptureSource? = nil) {
        if let capture, watchedCapture !== capture { return }
        rawMicCheck?.cancel()
        rawMicCheck = nil
        watchedCapture = nil
    }

    /// Gives `raw` up for the microphone itself once it stops delivering (`RawMicCheck`). Called when the stream has
    /// begun capturing it; ends by itself when the recording or its raw microphone changes.
    private static func watch(_ raw: RawMic, of capture: CaptureSource) {
        rawMicCheck?.cancel()
        var switched = DispatchTime.now().uptimeNanoseconds
        let check = DispatchSource.makeTimerSource(queue: .main)
        rawMicCheck = check
        watchedCapture = capture
        check.schedule(deadline: .now() + 0.5, repeating: 0.5)
        check.setEventHandler {
            func end() {
                if rawMicCheck === check {
                    rawMicCheck = nil
                    watchedCapture = nil
                }
                check.cancel()
            }
            guard currentCapture() === capture, capture.rawMic === raw else { return end() }
            let now = DispatchTime.now().uptimeNanoseconds
            // Do not mistake recording pause or hardware/system mute (AirPods stem pinch, Control Center, headset mute)
            // for a broken RawMic: reset the check baseline while paused or muted.
            if isRecordingPaused() || RawMic.isInputMuted(deviceUID: raw.source.id) || RawMic.isInputMuted(deviceUID: raw.uid) {
                switched = now
                return
            }
            let heard = capture.microphoneHeard.latest
            guard let failure = RawMicCheck.failure(switched: switched, lastBuffer: heard.buffer, lastSound: heard.sound,
                                                    now: now) else { return }
            end()
            RecLog.write(RawMicCheck.givenUpLine(failure, microphone: raw.source.name))
            capture.rawMicFailedUIDs.insert(raw.source.id)
            retriesLeft = 3
            schedule(after: 0, announce: false)
        }
        check.resume()
    }
}

/// A Bluetooth microphone as Holdfast records it: without the noise suppression macOS puts on it.
///
/// macOS runs a noise suppression of its own on the input of AirPods (Core Audio's hosted DSP offload "airpods noise
/// suppression", a neural network) for every app that does not use voice processing, ScreenCaptureKit included. On
/// the owner's AirPods Pro 2 it cut quiet speech out of recordings: a five-minute dictation on 2026-10-13 had 33 cuts
/// to about -85 dBFS over a clean Bluetooth link. An app can leave it out for itself (`kAudioDevicePropertyDSPOffloadBypass`,
/// 'dsOb', which Maramax sets), but ScreenCaptureKit opens the microphone in replayd, not in Holdfast. The stream
/// captures this device instead: an aggregate device whose only sub-device is the microphone and whose description
/// carries "dsp offload bypass override", which Core Audio takes out of the offloads of every client of the device,
/// replayd included (`HALS_MetaDevice::_CreateLegacyIOContextDescription` in CoreAudio, macOS 15.8.1). The value must
/// be a dictionary of the offloads to leave out: a number or a boolean there is ignored (tried 2026-10-12).
///
/// replayd must see the device, so it is public: other apps list it while a recording runs ("<microphone>
/// (Holdfast)", never chosen by itself as the default input), and Core Audio keeps it, across restarts too, until it
/// is removed (both checked on the owner's Mac, 2026-10-15). `remove` is called once the stream no longer captures from
/// it; `removeLeftovers` at launch takes away any that a crash or a kill left, `removeOwn` at quit any whose stream did
/// not stop. Its UID carries the process: a second copy of Holdfast, which quits at once, must not remove the first's.
/// Created on the main thread, removed from any.
final class RawMic: Sendable {
    /// The microphone it records
    let source: MicDevice
    /// Its own UID: what the stream is given as `microphoneCaptureDeviceID`
    let uid: String
    private let device: AudioObjectID
    private let removed = Atomic<Bool>(false)

    private init(source: MicDevice, uid: String, device: AudioObjectID) {
        self.source = source
        self.uid = uid
        self.device = device
    }

    /// Where the UID of every raw microphone of Holdfast begins; nil without a bundle identifier
    private static var everyRun: String? {
        return Bundle.main.bundleIdentifier.map { "\($0).raw-microphone." }
    }

    /// Where the UIDs of this process's raw microphones begin
    private static var thisRun: String? {
        return everyRun.map { "\($0)\(getpid())." }
    }

    /// Whether `uniqueID` is a raw microphone's: no microphone to offer or follow
    static func isRawMic(uniqueID: String) -> Bool {
        guard let prefix = everyRun else { return false }
        return uniqueID.hasPrefix(prefix)
    }

    /// The offloads macOS would put on the microphone `deviceUID` and its raw microphone leaves out, when it is an
    /// Apple/Beats Bluetooth microphone that has any; nil for any other device, which is captured as it is. Core Audio
    /// lists the same offloads for every device ('dsOa', the offloads available to this client; the built-in microphone
    /// and speakers list "airpods noise suppression" too), so transport plus Apple/Beats identity filter it cleanly.
    static func suppression(ofDeviceUID deviceUID: String) -> CFDictionary? {
        guard let device = device(uid: deviceUID) else { return nil }
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr,
              transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE else { return nil }
        let manufacturer = stringProperty(of: device, selector: kAudioObjectPropertyManufacturer) ?? ""
        let deviceName = name(of: device) ?? ""
        let isAppleOrBeats = manufacturer.localizedCaseInsensitiveContains("Apple")
            || manufacturer.localizedCaseInsensitiveContains("Beats")
            || deviceName.localizedCaseInsensitiveContains("AirPods")
            || deviceName.localizedCaseInsensitiveContains("Beats")
        guard isAppleOrBeats else { return nil }
        // kAudioDevicePropertyDSPOffloadsAvailable, not in the SDK's headers
        address = AudioObjectPropertyAddress(mSelector: 0x6473_4f61 /* 'dsOa' */, mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var offloads: Unmanaged<CFTypeRef>?
        size = UInt32(MemoryLayout<Unmanaged<CFTypeRef>?>.size)
        guard AudioObjectHasProperty(device, &address), AudioObjectGetPropertyData(device, &address, 0, nil, &size, &offloads) == noErr,
              let raw = offloads?.takeRetainedValue(), CFGetTypeID(raw) == CFDictionaryGetTypeID(),
              let found = raw as? NSDictionary, found.count > 0 else { return nil }
        return found as CFDictionary
    }

    /// Whether the input device `deviceUID` is muted in Core Audio (`kAudioDevicePropertyMute` on the input scope,
    /// checking main element 0 and channel 1, as AirPods stem mute, Control Center, and headset mute buttons set).
    static func isInputMuted(deviceUID: String) -> Bool {
        guard let device = device(uid: deviceUID) else { return false }
        for element in [kAudioObjectPropertyElementMain, AudioObjectPropertyElement(1)] {
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute,
                                                     mScope: kAudioObjectPropertyScopeInput,
                                                     mElement: element)
            guard AudioObjectHasProperty(device, &address) else { continue }
            var muted: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(device, &address, 0, nil, &size, &muted) == noErr, muted != 0 {
                return true
            }
        }
        return false
    }

    /// Makes the raw microphone of `source`, which leaves out `offloads` (`suppression(ofDeviceUID:)`)
    static func create(for source: MicDevice, leavingOut offloads: CFDictionary) throws -> RawMic {
        guard let prefix = thisRun else { throw RecordingError("A raw microphone needs the app's bundle identifier for its UID, and there is none.") }
        let uid = prefix + UUID().uuidString
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "\(source.name) (Holdfast)",
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceMainSubDeviceKey: source.id,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: source.id]],
            // Public: ScreenCaptureKit captures the microphone in another process, replayd
            kAudioAggregateDeviceIsPrivateKey: false,
            kAudioAggregateDeviceIsStackedKey: false,
            "dsp offload bypass override": offloads,
        ]
        var device = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &device)
        guard status == noErr, device != AudioObjectID(kAudioObjectUnknown) else {
            throw RecordingError("its raw microphone could not be created (Core Audio error \(status)).")
        }
        return RawMic(source: source, uid: uid, device: device)
    }

    /// Removes the device, once; a failure is logged, and `removeLeftovers` takes it at the next launch
    func remove() {
        guard !removed.exchange(true, ordering: .relaxed) else { return }
        let status = AudioHardwareDestroyAggregateDevice(device)
        if status != noErr { RecLog.write("Microphone: the raw microphone of \"\(source.name)\" could not be removed (Core Audio error \(status)); it is removed when Holdfast starts next") }
    }

    /// Removes every raw microphone of Holdfast there is. At launch, before any recording and only when no other copy
    /// runs: whatever a crash or a kill left. Returns how many it removed.
    static func removeLeftovers() -> Int {
        guard let prefix = everyRun else { return 0 }
        return remove(withPrefix: prefix)
    }

    /// Removes this process's raw microphones: at quit, one whose stream did not stop in time. Returns how many.
    static func removeOwn() -> Int {
        guard let prefix = thisRun else { return 0 }
        return remove(withPrefix: prefix)
    }

    private static func remove(withPrefix prefix: String) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        var devices = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == noErr else { return 0 }
        let actualCount = min(devices.count, Int(size) / MemoryLayout<AudioObjectID>.size)
        var count = 0
        for device in devices.prefix(actualCount) {
            guard let uid = uid(of: device), uid.hasPrefix(prefix) else { continue }
            let status = AudioHardwareDestroyAggregateDevice(device)
            if status == noErr { count += 1 } else { RecLog.write("Microphone: the raw microphone \(uid) could not be removed (Core Audio error \(status))") }
        }
        return count
    }

    static func uid(of device: AudioObjectID) -> String? {
        return stringProperty(of: device, selector: kAudioDevicePropertyDeviceUID)
    }

    static func name(of device: AudioObjectID) -> String? {
        return stringProperty(of: device, selector: kAudioObjectPropertyName)
    }

    static func name(ofDeviceUID deviceUID: String) -> String? {
        guard let device = device(uid: deviceUID) else { return nil }
        return name(of: device)
    }

    private static func stringProperty(of device: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr, let found = value else { return nil }
        return found.takeRetainedValue() as String
    }

    static func device(uid: String) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var cfUID = uid as CFString
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) { pointer in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<CFString>.size), pointer, &size, &device)
        }
        guard status == noErr, device != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return device
    }
}
