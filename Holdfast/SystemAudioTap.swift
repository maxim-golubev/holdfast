//
//  SystemAudioTap.swift
//  Holdfast
//

import AVFoundation
import CoreAudio
import CoreMedia
import Foundation
import Synchronization

// System audio through a Core Audio process tap (macOS 14.2+). ScreenCaptureKit's system audio leaves out what the
// system process avconferenced plays, which is the audio of FaceTime calls and of iPhone calls taken on the Mac; a
// tap of every process hears it. `SystemAudioTap` is one tap with its aggregate device and IOProc; what clocks that
// device is a `TapClock`. `SystemAudioSource` (SystemAudioSource.swift) keeps one running for a recording and
// rebuilds it the moment it stops delivering.
//
// Nothing here is left behind when the process ends, a crash included: the tap is created private
// (`CATapDescription.isPrivate`) and so is the aggregate device (`kAudioAggregateDeviceIsPrivateKey`), and Core
// Audio's headers (AudioHardware.h, CATapDescription.h) say a private tap or aggregate device is visible only to the
// process that created it and is destroyed with that process. `stop` still destroys both as soon as they are not
// needed, and every path out of a recording calls it.

/// The Core Audio calls a tap is made of, so the order of building and tearing down can be tested without the
/// hardware (`CoreAudioTapHardware` is the real one). Every call that can fail throws `SystemAudioTapError`.
protocol TapHardware {
    /// Holdfast's own audio process object, nil when it has none (a process gets one once it uses audio)
    func ownProcessObject() -> AudioObjectID?
    /// The current default output device
    func defaultOutputDevice() throws -> TapOutputDevice
    /// The Mac's built-in output (its speakers), nil when it has none that is alive
    func builtInOutputDevice() -> TapOutputDevice?
    /// Whether the device with this UID is connected and alive
    func isAlive(deviceUID: String) -> Bool
    /// Whether `device` is alive (`kAudioDevicePropertyDeviceIsAlive`)
    func isAlive(_ device: AudioObjectID) -> Bool
    /// A private global stereo tap of every process but `excluded`, which leaves what it taps audible
    func createTap(excluding excluded: [AudioObjectID]) throws -> (id: AudioObjectID, uid: String)
    /// `kAudioTapPropertyFormat`
    func tapFormat(_ tap: AudioObjectID) throws -> AudioStreamBasicDescription
    /// A private aggregate device with the tap as its sub-tap, drift compensated, and the output device `mainUID` as
    /// its main sub-device; with no sub-device at all when `mainUID` is nil
    func createAggregateDevice(name: String, uid: String, mainUID: String?, tapUID: String) throws -> AudioObjectID
    /// The device's nominal sample rate, nil when it cannot be read
    func nominalSampleRate(_ device: AudioObjectID) -> Double?
    /// What the device says about how long audio is on its way to an IOProc, nil when it cannot be read
    func inputDelay(_ device: AudioObjectID) -> TapInputDelay?
    func createIOProc(_ device: AudioObjectID, _ block: @escaping AudioDeviceIOBlock) throws -> AudioDeviceIOProcID
    /// How many streams the device has in its input (`input`) or output scope
    func streamCount(_ device: AudioObjectID, input: Bool) throws -> Int
    /// Which of the device's streams in the input or output scope the IOProc uses
    /// (`kAudioDevicePropertyIOProcStreamUsage`), one entry for each of them
    func setStreamUsage(_ device: AudioObjectID, _ proc: AudioDeviceIOProcID, input: Bool, _ isOn: [Bool]) throws
    func startDevice(_ device: AudioObjectID, _ proc: AudioDeviceIOProcID) throws
    func stopDevice(_ device: AudioObjectID, _ proc: AudioDeviceIOProcID) -> OSStatus
    func destroyIOProc(_ device: AudioObjectID, _ proc: AudioDeviceIOProcID) -> OSStatus
    func destroyAggregateDevice(_ device: AudioObjectID) -> OSStatus
    func destroyTap(_ tap: AudioObjectID) -> OSStatus
    /// Calls `changed` asynchronously on `queue` when one of `selectors` of `object` changes; nil when it cannot be watched
    func watch(_ object: AudioObjectID, _ selectors: [AudioObjectPropertySelector], queue: DispatchQueue, _ changed: @escaping () -> Void) -> TapListener?
    func unwatch(_ listener: TapListener)
    /// The audio process objects of `avconferenced`, the system process that plays FaceTime calls and phone calls
    /// taken on the Mac; empty while it has none (a process gets one when it uses audio)
    func callProcessObjects() -> [AudioObjectID]
    /// A private stereo tap of `processes` only, which leaves what it taps audible
    func createCallTap(of processes: [AudioObjectID]) throws -> (id: AudioObjectID, uid: String)
}

extension TapHardware {
    func isAlive(_ device: AudioObjectID) -> Bool { true }
    func inputDelay(_ device: AudioObjectID) -> TapInputDelay? { nil }
    func callProcessObjects() -> [AudioObjectID] { [] }
    func createCallTap(of processes: [AudioObjectID]) throws -> (id: AudioObjectID, uid: String) {
        throw SystemAudioTapError("A tap of single processes is not available")
    }
}

/// The figures a device gives for the way of its input to an IOProc, in frames: the device's latency and safety
/// offset in the input scope (`kAudioDevicePropertyLatency`, `kAudioDevicePropertySafetyOffset`), the latency of its
/// last input stream, which in the tap's aggregate device is the tap's (`kAudioStreamPropertyLatency`), and the size
/// of its IO buffers (`kAudioDevicePropertyBufferFrameSize`). Read for the log only: see
/// `SystemAudioBuffers.startTime`.
struct TapInputDelay: Equatable {
    var latency: UInt32
    var safetyOffset: UInt32
    var streamLatency: UInt32
    var bufferFrames: UInt32

    /// For the log, with the device's rate when it is known
    func text(rate: Double?) -> String {
        let frames = latency + safetyOffset + streamLatency + bufferFrames
        let time = rate.flatMap { $0 > 0 ? String(format: " (%.1f ms at %d Hz)", Double(frames) / $0 * 1000, Int($0)) : nil } ?? ""
        return "input latency \(latency), safety offset \(safetyOffset), stream latency \(streamLatency), IO buffer \(bufferFrames) frames: \(frames) in all\(time)"
    }
}

struct TapOutputDevice: Equatable {
    let id: AudioObjectID
    let uid: String
    let name: String
}

/// Listeners installed by `TapHardware.watch`, which `unwatch` removes: the properties of `object` that are watched,
/// and the `token` the hardware registered them under
final class TapListener {
    let object: AudioObjectID
    let addresses: [AudioObjectPropertyAddress]
    let token: UInt
    init(object: AudioObjectID, addresses: [AudioObjectPropertyAddress] = [], token: UInt = 0) {
        self.object = object
        self.addresses = addresses
        self.token = token
    }
}

/// A Core Audio call that failed, in words for the log and the notice
struct SystemAudioTapError: LocalizedError {
    let message: String
    init(_ step: String, _ status: OSStatus) {
        message = "\(step) failed (\(SystemAudioTapError.code(status)))"
    }
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }

    /// A four-character code where the status is one ('!obj'), the number otherwise
    static func code(_ status: OSStatus) -> String {
        let value = UInt32(bitPattern: status)
        let bytes = [UInt8(value >> 24 & 0xff), UInt8(value >> 16 & 0xff), UInt8(value >> 8 & 0xff), UInt8(value & 0xff)]
        if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7f }) { return "'\(String(decoding: bytes, as: UTF8.self))'" }
        return "\(status)"
    }
}

/// What clocks the private aggregate device a tap is in. Measured on the owner's Mac (Tools/tapexp.swift, in a
/// bundle with Holdfast's identity and permission): with the built-in output as the clock, with no sub-device at
/// all, and with the default output (AirPods) as the clock, the tap delivered the same ~94 buffers a second and heard
/// a sound played to the AirPods at the same level, also while another process held the AirPods' microphone with
/// voice processing. The tap follows the processes, not the device that clocks it. The default output is a poor
/// clock: AirPods change mode under a call (24 kHz), and an aggregate device clocked by them delivered nothing for a
/// whole 47-minute meeting. So the order is the built-in output, then no sub-device, then the default output last.
enum TapClock {
    /// The Mac's built-in output (its speakers, there in clamshell mode too), whatever the default output is
    case builtInOutput
    /// No sub-device: the tap alone
    case none
    /// The current default output device, the last resort
    case defaultOutput

    /// For the log
    var name: String {
        switch self {
        case .builtInOutput: return "the built-in output"
        case .none: return "no sub-device"
        case .defaultOutput: return "the default output"
        }
    }

    /// The constructions of the call tap, the second tap that records only `avconferenced`: on purpose not the
    /// process tap's. No sub-device first, the tap alone in its aggregate device, and the built-in output as its
    /// clock only when that cannot be built or does not deliver. What stops one tap is then less likely to stop both.
    static func callOrder(builtIn: TapOutputDevice?) -> [TapClock] {
        return builtIn == nil ? [.none] : [.none, .builtInOutput]
    }

    /// The constructions to try, best first: the built-in output when there is one, no sub-device, and the default
    /// output when it is another device than the built-in one
    static func order(builtIn: TapOutputDevice?, defaultOutput: TapOutputDevice?) -> [TapClock] {
        var order = [TapClock]()
        if builtIn != nil { order.append(.builtInOutput) }
        order.append(.none)
        if let output = defaultOutput, output.uid != builtIn?.uid { order.append(.defaultOutput) }
        return order
    }
}

/// One process tap: the tap, a private aggregate device clocked as `TapClock` says, and an IOProc that copies every
/// buffer into a `CMSampleBuffer` stamped on the host-time clock, the clock ScreenCaptureKit stamps its buffers with.
/// Built and started by `init`, torn down by `stop` (and by `deinit`), each once.
///
/// A buffer's time is the host time the IOProc reads when it is called (`mach_absolute_time`): the buffer ends then.
/// The time stamps Core Audio hands the IOProc are never read. They are the aggregate device's, and around call
/// events they were wrong on the owner's Mac while the audio itself kept coming: 12 s in the future as a FaceTime
/// call connected, 1100 s as it ended, 4.77 s as another app switched voice processing on with AirPods in call mode.
/// A recording placed by them loses everything after a jump back. The host clock read here cannot jump, and being
/// read on the IO thread it does not move with how long the buffer then waits for the sample queue.
///
/// The IOProc uses only the tap's stream (`useTapStreamOnly`): an output device in the aggregate device is there for
/// its clock alone. The aggregate device runs from `AudioDeviceStart` on, delivering zeros while nothing plays, so
/// the track is continuous from the first moment (it is not made to wait for the first sound, which
/// `kAudioAggregateDeviceTapAutoStartKey` would do).
///
/// Threads: `init` and `stop` run on the thread of the owner (`SystemAudioSource`'s queue). The IOProc runs on Core
/// Audio's real-time IO thread and only reads the host time, copies the audio out of the IO buffer, stamps it and
/// calls `deliver`.
final class SystemAudioTap: SystemAudioTapping {
    /// The name of the aggregate device. `MicSelection.getMicrophone` leaves it out: inside this process it is an
    /// input device like any.
    static let deviceName = "Holdfast System Audio"

    let clock: TapClock
    /// The device that clocks it, nil for `TapClock.none`
    let clockDevice: TapOutputDevice?
    /// What the IOProc delivers: the tap's format at the rate of the aggregate device
    let format: AudioStreamBasicDescription
    private let hardware: TapHardware
    private let logName: String
    private let tap: AudioObjectID
    private let aggregate: AudioObjectID
    private let proc: AudioDeviceIOProcID
    private let gate: Gate
    private var listeners = [TapListener]()
    private var stopped = false

    /// Closed once the aggregate device or the device that clocks it has changed its rate, or that device has gone
    /// away: from then on the IOProc hands nothing on until the tap is rebuilt, since its buffers may come at the new
    /// rate and `format` still says the old one
    final class Gate: Sendable {
        private let closed = Atomic<Bool>(false)
        var isOpen: Bool { !closed.load(ordering: .acquiring) }
        /// Closes the gate. Returns true on the first transition from open to closed.
        @discardableResult
        func close() -> Bool { !closed.exchange(true, ordering: .acquiringAndReleasing) }
    }

    /// Builds the tap clocked as `clock` says and starts it: a tap of everything the Mac plays but Holdfast itself,
    /// or, with `processes`, of those audio process objects only (the call tap). `deliver` gets every buffer, on the
    /// IO thread; `outputChanged` is called when the rate changes or the clock's device goes away (AirPods switching
    /// to their call mode change their rate), which the tap must be rebuilt for. Throws, with everything it created
    /// destroyed again, when any step fails.
    init(hardware: TapHardware, clock: TapClock, processes: [AudioObjectID]? = nil, logName: String? = nil, queue: DispatchQueue,
         deliver: @escaping (CMSampleBuffer) -> Void, outputChanged: @escaping () -> Void) throws {
        self.hardware = hardware
        let logName = logName ?? (processes == nil ? "System audio tap" : "Call audio tap")
        self.logName = logName
        let gate = Gate()
        let own = hardware.ownProcessObject()
        let clockDevice: TapOutputDevice?
        switch clock {
        case .builtInOutput:
            guard let device = hardware.builtInOutputDevice() else { throw SystemAudioTapError("This Mac has no built-in output device") }
            clockDevice = device
        case .none:
            clockDevice = nil
        case .defaultOutput:
            clockDevice = try hardware.defaultOutputDevice()
        }
        let tap = try processes.map { try hardware.createCallTap(of: $0) } ?? hardware.createTap(excluding: own.map { [$0] } ?? [])
        // Undone in reverse order when a later step fails
        var undo: [() -> Void] = [{ _ = hardware.destroyTap(tap.id) }]
        func fail(_ error: Error) -> Error {
            undo.reversed().forEach { $0() }
            return error
        }
        let format: AudioStreamBasicDescription
        let clockRate: Double?
        let aggregate: AudioObjectID
        let proc: AudioDeviceIOProcID
        do {
            let tapFormat = try hardware.tapFormat(tap.id)
            let uid = "\(Bundle.main.bundleIdentifier ?? "Holdfast").systemaudio.\(UUID().uuidString)"
            aggregate = try hardware.createAggregateDevice(name: SystemAudioTap.deviceName, uid: uid, mainUID: clockDevice?.uid, tapUID: tap.uid)
            undo.append { _ = hardware.destroyAggregateDevice(aggregate) }
            format = try SystemAudioBuffers.ioFormat(tap: tapFormat, deviceRate: hardware.nominalSampleRate(aggregate))
            clockRate = clockDevice.flatMap { hardware.nominalSampleRate($0.id) }
            if format.mSampleRate != tapFormat.mSampleRate {
                RecLog.write("\(logName): the tap's format is \(Int(tapFormat.mSampleRate)) Hz, the device's \(Int(format.mSampleRate)) Hz; the device's rate is used")
            }
            let description = try SystemAudioBuffers.formatDescription(format)
            proc = try hardware.createIOProc(aggregate) { _, input, _, output, _ in
                // When these frames arrived, before anything else is done. The device's own time stamps (the
                // parameters not named here) are not looked at.
                let arrived = mach_absolute_time()
                // The aggregate device has its main device's output streams too, turned off for this IOProc (their
                // buffers are then NULL); should that have failed, nothing is played through them
                for buffer in UnsafeMutableAudioBufferListPointer(output) {
                    if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
                }
                guard gate.isOpen, let sample = SystemAudioBuffers.sampleBuffer(from: input, format: format, description: description, arrivedAt: arrived) else { return }
                deliver(sample)
            }
            undo.append { _ = hardware.destroyIOProc(aggregate, proc) }
            SystemAudioTap.useTapStreamOnly(hardware, aggregate, proc, logName: logName)
            try hardware.startDevice(aggregate, proc)
            // What the device itself says its input is late by, to be held against what the mix measures between
            // the tap's audio and the backup's (`SystemAudioAlignment`)
            if let delay = hardware.inputDelay(aggregate) {
                RecLog.write("\(logName): its device reports " + delay.text(rate: hardware.nominalSampleRate(aggregate)))
            }
        } catch {
            throw fail(error)
        }
        self.clock = clock
        self.clockDevice = clockDevice
        self.format = format
        self.tap = tap.id
        self.aggregate = aggregate
        self.proc = proc
        self.gate = gate
        // Only a real change is passed on: a notification that changed nothing must not rebuild the tap, which would
        // notify again. Use `format.mSampleRate` (not a post-start re-read) so a rate change during `startDevice` is
        // always caught, check alive status on both `aggregate` and `clockDevice`, and run all Core Audio HAL queries
        // on `queue` (never re-entrantly inside Core Audio's HAL notification thread).
        let aggregateRate = format.mSampleRate
        let changed = {
            guard gate.isOpen else { return }
            let rateChanged = { (device: AudioObjectID, built: Double?) -> Bool in
                guard let now = hardware.nominalSampleRate(device), let built else { return false }
                return now != built
            }
            let aggregateGone = !hardware.isAlive(aggregate)
            let clockGone = clockDevice.map { !hardware.isAlive(deviceUID: $0.uid) } ?? false
            if rateChanged(aggregate, aggregateRate) || clockDevice.map({ rateChanged($0.id, clockRate) }) == true || aggregateGone || clockGone {
                if gate.close() { outputChanged() }
            }
        }
        let selectors = [kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyDeviceIsAlive]
        listeners = ([aggregate] + (clockDevice.map { [$0.id] } ?? [])).compactMap { hardware.watch($0, selectors, queue: queue, changed) }
        // Catch any sample-rate change or device death that happened between building `format` and installing listeners
        changed()
    }

    /// Which of the aggregate device's streams its IOProc uses: of the input streams only the last, the tap's (the
    /// main device's own input streams come first), and none of the output streams
    static func streamUsage(streams: Int, input: Bool) -> [Bool] {
        return (0..<max(0, streams)).map { input && $0 == streams - 1 }
    }

    /// Turns off, for the IOProc, every stream of the aggregate device but the tap's, so the output device in it gives
    /// only the clock. Its input, the microphone of a headset or AirPods, is then not opened: an open microphone puts
    /// Bluetooth headphones in their narrowband call mode, for what the user hears too, and shows Holdfast as using
    /// the microphone. A failure is logged and the tap is used all the same.
    private static func useTapStreamOnly(_ hardware: TapHardware, _ aggregate: AudioObjectID, _ proc: AudioDeviceIOProcID, logName: String) {
        for input in [true, false] {
            do {
                let streams = try hardware.streamCount(aggregate, input: input)
                guard streams > 0 else { continue }
                try hardware.setStreamUsage(aggregate, proc, input: input, streamUsage(streams: streams, input: input))
            } catch {
                RecLog.write("\(logName): the output device's own \(input ? "input" : "output") streams stay on: \(error.localizedDescription)")
            }
        }
    }

    deinit {
        stop()
    }

    /// What clocks it, for the log: `the built-in output "MacBook Pro Speakers"`, `no sub-device`
    var clockText: String { clockDevice.map { "\(clock.name) \"\($0.name)\"" } ?? clock.name }

    var formatText: String { SystemAudioBuffers.describe(format) }

    /// Stops the device, then destroys the IOProc, the aggregate device and the tap, in that order. Once: later calls
    /// do nothing. When it returns the IOProc is not called any more.
    func stop() {
        guard !stopped else { return }
        stopped = true
        gate.close()
        listeners.forEach { hardware.unwatch($0) }
        listeners = []
        let steps: [(String, () -> OSStatus)] = [
            ("Stopping the device", { [hardware, aggregate, proc] in hardware.stopDevice(aggregate, proc) }),
            ("Destroying the IOProc", { [hardware, aggregate, proc] in hardware.destroyIOProc(aggregate, proc) }),
            ("Destroying the aggregate device", { [hardware, aggregate] in hardware.destroyAggregateDevice(aggregate) }),
            ("Destroying the tap", { [hardware, tap] in hardware.destroyTap(tap) }),
        ]
        for (step, call) in steps {
            let status = call()
            if status != noErr { RecLog.write("\(logName): \(step) failed (\(SystemAudioTapError.code(status)))") }
        }
    }
}

// MARK: - Buffers

/// What the IOProc does with a buffer, and the formats involved. Pure, so the tests run it with buffers of their own.
enum SystemAudioBuffers {
    /// The format of the IO buffers: the tap's (channels, sample type, interleaving) at the aggregate device's rate,
    /// which is the main device's: drift compensation brings the tap to that clock. Throws for anything but linear PCM.
    static func ioFormat(tap: AudioStreamBasicDescription, deviceRate: Double?) throws -> AudioStreamBasicDescription {
        guard tap.mFormatID == kAudioFormatLinearPCM, tap.mChannelsPerFrame > 0, tap.mBytesPerFrame > 0, tap.mBitsPerChannel > 0 else {
            throw SystemAudioTapError("The tap delivers a format that cannot be recorded (\(describe(tap)))")
        }
        var format = tap
        if let rate = deviceRate, rate > 0 { format.mSampleRate = rate }
        guard format.mSampleRate > 0 else { throw SystemAudioTapError("The tap has no sample rate") }
        return format
    }

    static func isInterleaved(_ format: AudioStreamBasicDescription) -> Bool {
        return format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
    }

    /// "48000 Hz, 2 ch, float32 interleaved"
    static func describe(_ format: AudioStreamBasicDescription) -> String {
        let float = format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        return "\(Int(format.mSampleRate)) Hz, \(format.mChannelsPerFrame) ch, \(float ? "float" : "int")\(format.mBitsPerChannel) \(isInterleaved(format) ? "interleaved" : "non-interleaved")"
    }

    /// The format description of buffers in `format`, with a stereo or mono layout where it has two or one channels
    static func formatDescription(_ format: AudioStreamBasicDescription) throws -> CMAudioFormatDescription {
        var asbd = format
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = format.mChannelsPerFrame == 2 ? kAudioChannelLayoutTag_Stereo
            : format.mChannelsPerFrame == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Unknown | format.mChannelsPerFrame
        var description: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: MemoryLayout<AudioChannelLayout>.size,
                                                    layout: &layout, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description)
        guard status == noErr, let made = description else { throw SystemAudioTapError("Describing the tap's format", status) }
        return made
    }

    /// How many buffers of an AudioBufferList one stream in `format` takes
    static func bufferCount(_ format: AudioStreamBasicDescription) -> Int {
        return isInterleaved(format) ? 1 : Int(format.mChannelsPerFrame)
    }

    /// Frames in an IO buffer list, counted from the tap's buffers (the last ones of the list: an aggregate device
    /// lists its main device's input streams, if it has any, before its taps; those are turned off, their buffers
    /// NULL, and not looked at). Nil when the list does not hold the tap's stream in `format`.
    static func frames(in list: UnsafePointer<AudioBufferList>, format: AudioStreamBasicDescription) -> Int? {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        let count = bufferCount(format)
        guard count > 0, buffers.count >= count, format.mBytesPerFrame > 0 else { return nil }
        let channels = isInterleaved(format) ? format.mChannelsPerFrame : 1
        var frames: Int?
        for index in (buffers.count - count)..<buffers.count {
            let buffer = buffers[index]
            guard buffer.mData != nil, buffer.mNumberChannels == channels, buffer.mDataByteSize % format.mBytesPerFrame == 0 else { return nil }
            let these = Int(buffer.mDataByteSize / format.mBytesPerFrame)
            if let known = frames, known != these { return nil }
            frames = these
        }
        guard let found = frames, found > 0 else { return nil }
        return found
    }

    /// When a buffer of `frames` frames at `rate` that arrived at the host time `hostTime` (in the units of
    /// `mach_absolute_time`) starts, on the host-time clock: it ends when it arrived.
    ///
    /// That is later than the sound was played by whatever the device held it for. Measured on 2026-10-07 the tap's
    /// audio was a constant 52.4 ms (2515 frames at 48 kHz) later in its track than ScreenCaptureKit's. The device's
    /// own figures (`TapInputDelay`) are not subtracted here: those of the aggregate device can only be read from a
    /// tap that exists, and what could be read without one does not add up to it (the built-in output that clocks
    /// it: output latency 70, safety offset 74, stream latency 690 frames, with the tap's IO buffer of 1024 frames
    /// 1858 of the 2515). They are logged at every build instead, and the mix measures the real offset from the
    /// sound of the two tracks and moves the tap's audio by it (`SystemAudioAlignment`), which is the final word.
    static func startTime(arrivedAt hostTime: UInt64, frames: Int, rate: Double) -> CMTime {
        let end = CMClockMakeHostTimeFromSystemUnits(hostTime)
        guard rate > 0, frames > 0 else { return end }
        return CMTimeSubtract(end, CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(rate.rounded())))
    }

    /// A sample buffer holding a copy of the tap's audio in an IO buffer list that arrived at the host time
    /// `hostTime`, which is where it ends. Nil when the list does not hold the tap's stream in `format`.
    static func sampleBuffer(from list: UnsafePointer<AudioBufferList>, format: AudioStreamBasicDescription,
                             description: CMAudioFormatDescription, arrivedAt hostTime: UInt64) -> CMSampleBuffer? {
        guard let frames = frames(in: list, format: format) else { return nil }
        return sampleBuffer(from: list, format: format, description: description, at: startTime(arrivedAt: hostTime, frames: frames, rate: format.mSampleRate))
    }

    /// A sample buffer holding a copy of the tap's audio in an IO buffer list, starting at `pts`. Nil when the list
    /// does not hold the tap's stream in `format`. Called on the IO thread: it allocates the copy and nothing else
    /// (an AudioBufferList as well only when the list has other streams in front of the tap's), and does not wait.
    static func sampleBuffer(from list: UnsafePointer<AudioBufferList>, format: AudioStreamBasicDescription,
                             description: CMAudioFormatDescription, at pts: CMTime) -> CMSampleBuffer? {
        guard pts.isNumeric, format.mSampleRate > 0, let frames = frames(in: list, format: format) else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(format.mSampleRate.rounded())),
                                        presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var created: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil,
                                   refcon: nil, formatDescription: description, sampleCount: CMItemCount(frames),
                                   sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0,
                                   sampleSizeArray: nil, sampleBufferOut: &created) == noErr,
              let sampleBuffer = created else { return nil }
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        let count = bufferCount(format)
        // Copies the audio into a block buffer of the sample buffer's own
        func copy(_ tapList: UnsafePointer<AudioBufferList>) -> Bool {
            return CMSampleBufferSetDataBufferFromAudioBufferList(sampleBuffer, blockBufferAllocator: kCFAllocatorDefault,
                                                                  blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0,
                                                                  bufferList: tapList) == noErr
        }
        if buffers.count == count { return copy(list) ? sampleBuffer : nil }
        // Only the tap's buffers, the last ones
        let tapOnly = AudioBufferList.allocate(maximumBuffers: count)
        defer { free(tapOnly.unsafeMutablePointer) }
        for index in 0..<count { tapOnly[index] = buffers[buffers.count - count + index] }
        return copy(tapOnly.unsafePointer) ? sampleBuffer : nil
    }
}

/// Turns the tap's buffers into the format ScreenCaptureKit delivers system audio in, 48 kHz stereo 32-bit float with
/// one buffer per channel, so the writer and the monitor take them exactly like ScreenCaptureKit's. A buffer already
/// in that format is passed on as it is. Others are converted, resampled when their rate differs (an output device
/// at 44.1 kHz, AirPods in their call mode), and each converted buffer starts where the one before it ended as long
/// as that is within `tolerance` of its own time; otherwise, after a gap or once the device's clock has drifted that
/// far, it starts at its own time. Sample queue only.
final class SystemAudioConverter {
    static let sampleRate: Double = 48000
    static let tolerance: Double = 0.1

    let outputFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    /// Where the next converted buffer starts, and where the next input buffer is expected
    private var nextOutput = CMTime.invalid
    private var nextInput = CMTime.invalid
    private var errorLogged = false

    init?() {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: SystemAudioConverter.sampleRate, channels: 2) else { return nil }
        outputFormat = format
    }

    /// Whether buffers in `format` go on as they are
    static func isDelivered(as format: AudioStreamBasicDescription) -> Bool {
        return format.mFormatID == kAudioFormatLinearPCM && format.mSampleRate == sampleRate && format.mChannelsPerFrame == 2
            && format.mBitsPerChannel == 32 && format.mBytesPerFrame == 4
            && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
            && format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0
            && format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
    }

    /// Whether buffers in `format` are 48 kHz stereo float32 interleaved (the common tap format), which can be
    /// deinterleaved directly without `AVAudioConverter`.
    static func isInterleaved48kStereoFloat(_ format: AudioStreamBasicDescription) -> Bool {
        return format.mFormatID == kAudioFormatLinearPCM && format.mSampleRate == sampleRate && format.mChannelsPerFrame == 2
            && format.mBitsPerChannel == 32 && format.mBytesPerFrame == 8
            && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
            && format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0
            && format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
    }

    /// Forgets the timeline and the resampler's state: the next buffer comes from another device
    func reset() {
        converter = nil
        inputFormat = nil
        nextOutput = .invalid
        nextInput = .invalid
        errorLogged = false
    }

    private func deinterleaveStereoFloat(_ sampleBuffer: CMSampleBuffer, at pts: CMTime) -> CMSampleBuffer? {
        let frames = sampleBuffer.numSamples
        guard frames > 0, frames <= Int(UInt32.max) else { return nil }
        let frameCount = AVAudioFrameCount(frames)
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: frameCount),
              let channels = output.floatChannelData else { return nil }
        output.frameLength = frameCount
        let left = channels[0]
        let right = channels[1]
        let copied: Bool = (try? sampleBuffer.withAudioBufferList { list, _ -> Bool in
            guard let part = list.first, let raw = part.mData else { return false }
            let expectedBytes = frames * 2 * MemoryLayout<Float>.size
            guard Int(part.mDataByteSize) >= expectedBytes else { return false }
            let src = raw.assumingMemoryBound(to: Float.self)
            for i in 0..<frames {
                left[i] = src[i * 2]
                right[i] = src[i * 2 + 1]
            }
            return true
        }) ?? false
        guard copied else { return nil }
        return AudioSilence.sampleBuffer(from: output, description: outputFormat.formatDescription, at: pts)
    }

    private static func audioFormat(from description: CMAudioFormatDescription, asbd: AudioStreamBasicDescription) -> AVAudioFormat? {
        let direct = AVAudioFormat(cmAudioFormatDescription: description)
        if direct.sampleRate > 0, direct.channelCount > 0 { return direct }
        var copy = asbd
        guard copy.mSampleRate > 0, copy.mChannelsPerFrame > 0 else { return nil }
        if copy.mChannelsPerFrame > 2 {
            guard let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | copy.mChannelsPerFrame) else { return nil }
            return AVAudioFormat(streamDescription: &copy, channelLayout: layout)
        }
        return AVAudioFormat(streamDescription: &copy)
    }

    private static func configureChannelMap(of converter: AVAudioConverter, input: AVAudioFormat, output: AVAudioFormat) {
        let map = converter.channelMap
        let needsMap = map.isEmpty || map.allSatisfy { $0.intValue < 0 } || (input.channelCount > 2 && map.contains { $0.intValue < 0 })
        guard needsMap, input.channelCount > 0, output.channelCount > 0 else { return }
        let inCh = Int(input.channelCount)
        let outCh = Int(output.channelCount)
        converter.channelMap = (0..<outCh).map { NSNumber(value: $0 < inCh ? $0 : 0) }
    }

    /// The buffer in the delivered format, nil when there is nothing to hand on yet (a resampler that is filling up)
    /// or it cannot be converted
    func convert(_ sampleBuffer: CMSampleBuffer) -> CMSampleBuffer? {
        guard let description = sampleBuffer.formatDescription, let asbd = description.audioStreamBasicDescription else { return nil }
        let pts = sampleBuffer.presentationTimeStamp
        guard pts.isNumeric else { return nil }
        if SystemAudioConverter.isDelivered(as: asbd) {
            reset()
            return sampleBuffer
        }
        if SystemAudioConverter.isInterleaved48kStereoFloat(asbd) {
            reset()
            return deinterleaveStereoFloat(sampleBuffer, at: pts)
        }
        guard let format = SystemAudioConverter.audioFormat(from: description, asbd: asbd) else { return nil }
        if converter == nil || inputFormat != format {
            let created = AVAudioConverter(from: format, to: outputFormat)
            if let created {
                SystemAudioConverter.configureChannelMap(of: created, input: format, output: outputFormat)
            }
            converter = created
            inputFormat = format
            nextOutput = .invalid
            nextInput = .invalid
        }
        guard let converter = converter else { return nil }
        let inputFrames = sampleBuffer.numSamples
        let follows = nextInput.isNumeric && abs(CMTimeGetSeconds(CMTimeSubtract(pts, nextInput))) <= SystemAudioConverter.tolerance
        if !follows { converter.reset() }
        nextInput = CMTimeAdd(pts, CMTime(value: CMTimeValue(inputFrames), timescale: CMTimeScale(format.sampleRate.rounded())))
        var start = pts
        if follows, nextOutput.isNumeric, abs(CMTimeGetSeconds(CMTimeSubtract(nextOutput, pts))) <= SystemAudioConverter.tolerance {
            start = nextOutput
        }
        let outputRate = SystemAudioConverter.sampleRate
        var conversionFailed = false
        let converted = try? sampleBuffer.withAudioBufferList { list, _ -> AVAudioPCMBuffer? in
            guard let input = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: list.unsafePointer) else { return nil }
            let capacity = AVAudioFrameCount((Double(input.frameLength) * outputRate / format.sampleRate).rounded(.up)) + 1024
            guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return nil }
            var consumed = false
            var error: NSError?
            // .noDataNow (rather than .endOfStream) keeps the resampler's state for the next buffer
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                if consumed {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                inputStatus.pointee = .haveData
                return input
            }
            if status == .error {
                conversionFailed = true
                if !errorLogged {
                    errorLogged = true
                    RecLog.write("System audio conversion failed: \(String(describing: error))")
                }
                return nil
            }
            return output
        }
        if conversionFailed {
            self.converter = nil
            return nil
        }
        guard let output = converted else { return nil }
        errorLogged = false
        nextOutput = start
        guard output.frameLength > 0,
              let buffer = AudioSilence.sampleBuffer(from: output, description: outputFormat.formatDescription, at: start) else { return nil }
        nextOutput = CMTimeAdd(start, CMTime(value: CMTimeValue(output.frameLength), timescale: CMTimeScale(outputRate)))
        return buffer
    }
}

// MARK: - The hardware

/// The Core Audio calls behind `SystemAudioTap`
struct CoreAudioTapHardware: TapHardware {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    /// The system process that plays the audio of FaceTime calls and of phone calls taken on the Mac
    static let callProcess = "avconferenced"
    private static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        return AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T) -> OSStatus {
        var address = address(selector)
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) }
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var value: Unmanaged<CFString>?
        guard read(object, selector, &value) == noErr, let found = value else { return nil }
        return found.takeRetainedValue() as String
    }

    func ownProcessObject() -> AudioObjectID? {
        var address = CoreAudioTapHardware.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid()
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(CoreAudioTapHardware.system, &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        guard status == noErr, object != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return object
    }

    func defaultOutputDevice() throws -> TapOutputDevice {
        var device = AudioObjectID(kAudioObjectUnknown)
        let status = CoreAudioTapHardware.read(CoreAudioTapHardware.system, kAudioHardwarePropertyDefaultOutputDevice, &device)
        guard status == noErr else { throw SystemAudioTapError("Reading the default output device", status) }
        guard device != AudioObjectID(kAudioObjectUnknown), let uid = CoreAudioTapHardware.string(device, kAudioDevicePropertyDeviceUID) else {
            throw SystemAudioTapError("There is no output device")
        }
        return TapOutputDevice(id: device, uid: uid, name: CoreAudioTapHardware.string(device, kAudioObjectPropertyName) ?? uid)
    }

    func builtInOutputDevice() -> TapOutputDevice? {
        var address = CoreAudioTapHardware.address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(CoreAudioTapHardware.system, &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        var devices = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(CoreAudioTapHardware.system, &address, 0, nil, &size, &devices) == noErr else { return nil }
        let count = min(devices.count, Int(size) / MemoryLayout<AudioObjectID>.size)
        var found = [TapOutputDevice]()
        for device in devices.prefix(count) {
            var transport: UInt32 = 0
            guard CoreAudioTapHardware.read(device, kAudioDevicePropertyTransportType, &transport) == noErr, transport == kAudioDeviceTransportTypeBuiltIn,
                  ((try? streamCount(device, input: false)) ?? 0) > 0,
                  let uid = CoreAudioTapHardware.string(device, kAudioDevicePropertyDeviceUID), isAlive(device) else { continue }
            found.append(TapOutputDevice(id: device, uid: uid, name: CoreAudioTapHardware.string(device, kAudioObjectPropertyName) ?? uid))
        }
        // The speakers rather than a headphone jack, which comes and goes with the headphones
        return found.first { $0.uid.localizedCaseInsensitiveContains("speaker") } ?? found.first { $0.name.localizedCaseInsensitiveContains("speaker") } ?? found.first
    }

    func isAlive(_ device: AudioObjectID) -> Bool {
        var alive: UInt32 = 0
        return CoreAudioTapHardware.read(device, kAudioDevicePropertyDeviceIsAlive, &alive) == noErr && alive != 0
    }

    func isAlive(deviceUID: String) -> Bool {
        var address = CoreAudioTapHardware.address(kAudioHardwarePropertyTranslateUIDToDevice)
        var uid = deviceUID as CFString
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &uid) { pointer in
            AudioObjectGetPropertyData(CoreAudioTapHardware.system, &address, UInt32(MemoryLayout<CFString>.size), pointer, &size, &device)
        }
        guard status == noErr, device != AudioObjectID(kAudioObjectUnknown) else { return false }
        return isAlive(device)
    }

    func createTap(excluding excluded: [AudioObjectID]) throws -> (id: AudioObjectID, uid: String) {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        description.name = SystemAudioTap.deviceName
        description.isPrivate = true
        // What is tapped stays audible
        description.muteBehavior = .unmuted
        var tap = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &tap)
        guard status == noErr, tap != AudioObjectID(kAudioObjectUnknown) else { throw SystemAudioTapError("Creating the process tap", status) }
        guard let uid = CoreAudioTapHardware.string(tap, kAudioTapPropertyUID) else {
            _ = AudioHardwareDestroyProcessTap(tap)
            throw SystemAudioTapError("Reading the tap's UID")
        }
        return (tap, uid)
    }

    func callProcessObjects() -> [AudioObjectID] {
        var address = CoreAudioTapHardware.address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(CoreAudioTapHardware.system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(CoreAudioTapHardware.system, &address, 0, nil, &size, &objects) == noErr else { return [] }
        objects = Array(objects.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
        return objects.filter { object in
            // By its bundle identifier when it has one, else by the name of its executable
            if let bundle = CoreAudioTapHardware.string(object, kAudioProcessPropertyBundleID), !bundle.isEmpty {
                return bundle.localizedCaseInsensitiveContains(CoreAudioTapHardware.callProcess)
            }
            var pid: pid_t = 0
            guard CoreAudioTapHardware.read(object, kAudioProcessPropertyPID, &pid) == noErr, pid > 0 else { return false }
            var path = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
            return (String(cString: path) as NSString).lastPathComponent == CoreAudioTapHardware.callProcess
        }.sorted()
    }

    func createCallTap(of processes: [AudioObjectID]) throws -> (id: AudioObjectID, uid: String) {
        let description = CATapDescription(stereoMixdownOfProcesses: processes)
        description.name = SystemAudioTap.deviceName
        description.isPrivate = true
        description.muteBehavior = .unmuted
        var tap = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &tap)
        guard status == noErr, tap != AudioObjectID(kAudioObjectUnknown) else { throw SystemAudioTapError("Creating the call tap", status) }
        guard let uid = CoreAudioTapHardware.string(tap, kAudioTapPropertyUID) else {
            _ = AudioHardwareDestroyProcessTap(tap)
            throw SystemAudioTapError("Reading the call tap's UID")
        }
        return (tap, uid)
    }

    func tapFormat(_ tap: AudioObjectID) throws -> AudioStreamBasicDescription {
        var format = AudioStreamBasicDescription()
        let status = CoreAudioTapHardware.read(tap, kAudioTapPropertyFormat, &format)
        guard status == noErr else { throw SystemAudioTapError("Reading the tap's format", status) }
        return format
    }

    func createAggregateDevice(name: String, uid: String, mainUID: String?, tapUID: String) throws -> AudioObjectID {
        var description: [String: Any] = [
            kAudioAggregateDeviceNameKey: name,
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            // No kAudioAggregateDeviceTapAutoStartKey: with it the start waits for the first sound a tapped process
            // plays, and a recording started in silence would get no system audio until then
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: true]],
        ]
        if let mainUID {
            description[kAudioAggregateDeviceMainSubDeviceKey] = mainUID
            description[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: mainUID]]
        }
        var device = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &device)
        guard status == noErr, device != AudioObjectID(kAudioObjectUnknown) else { throw SystemAudioTapError("Creating the aggregate device", status) }
        return device
    }

    func nominalSampleRate(_ device: AudioObjectID) -> Double? {
        var rate: Float64 = 0
        guard CoreAudioTapHardware.read(device, kAudioDevicePropertyNominalSampleRate, &rate) == noErr, rate > 0 else { return nil }
        return rate
    }

    func inputDelay(_ device: AudioObjectID) -> TapInputDelay? {
        func frames(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> UInt32? {
            var address = CoreAudioTapHardware.address(selector, scope)
            var value: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
        }
        let input = kAudioObjectPropertyScopeInput
        guard let latency = frames(device, kAudioDevicePropertyLatency, input), let safety = frames(device, kAudioDevicePropertySafetyOffset, input),
              let buffer = frames(device, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal) else { return nil }
        // The last input stream is the tap's
        var address = CoreAudioTapHardware.address(kAudioDevicePropertyStreams, input)
        var size: UInt32 = 0
        var stream: UInt32 = 0
        if AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 {
            var streams = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
            if AudioObjectGetPropertyData(device, &address, 0, nil, &size, &streams) == noErr {
                let count = min(streams.count, Int(size) / MemoryLayout<AudioStreamID>.size)
                if let last = streams.prefix(count).last {
                    stream = frames(last, kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal) ?? 0
                }
            }
        }
        return TapInputDelay(latency: latency, safetyOffset: safety, streamLatency: stream, bufferFrames: buffer)
    }

    func createIOProc(_ device: AudioObjectID, _ block: @escaping AudioDeviceIOBlock) throws -> AudioDeviceIOProcID {
        var proc: AudioDeviceIOProcID?
        // No queue: the block runs on the device's IO thread
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil, block)
        guard status == noErr, let made = proc else { throw SystemAudioTapError("Creating the IOProc", status) }
        return made
    }

    func streamCount(_ device: AudioObjectID, input: Bool) throws -> Int {
        var address = CoreAudioTapHardware.address(kAudioDevicePropertyStreams, input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size)
        guard status == noErr else { throw SystemAudioTapError("Reading the aggregate device's streams", status) }
        return Int(size) / MemoryLayout<AudioStreamID>.size
    }

    func setStreamUsage(_ device: AudioObjectID, _ proc: AudioDeviceIOProcID, input: Bool, _ isOn: [Bool]) throws {
        // AudioHardwareIOProcStreamUsage: the IOProc, the number of streams, then a UInt32 for each stream
        typealias Usage = AudioHardwareIOProcStreamUsage
        guard let procOffset = MemoryLayout<Usage>.offset(of: \Usage.mIOProc),
              let countOffset = MemoryLayout<Usage>.offset(of: \Usage.mNumberStreams),
              let flagsOffset = MemoryLayout<Usage>.offset(of: \Usage.mStreamIsOn) else {
            throw SystemAudioTapError("The stream usage cannot be described")
        }
        let size = max(MemoryLayout<Usage>.size, flagsOffset + isOn.count * MemoryLayout<UInt32>.size)
        let usage = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<Usage>.alignment)
        defer { usage.deallocate() }
        usage.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        usage.storeBytes(of: unsafeBitCast(proc, to: UnsafeMutableRawPointer.self), toByteOffset: procOffset, as: UnsafeMutableRawPointer.self)
        usage.storeBytes(of: UInt32(isOn.count), toByteOffset: countOffset, as: UInt32.self)
        for (index, on) in isOn.enumerated() {
            usage.storeBytes(of: on ? 1 : 0, toByteOffset: flagsOffset + index * MemoryLayout<UInt32>.size, as: UInt32.self)
        }
        var address = CoreAudioTapHardware.address(kAudioDevicePropertyIOProcStreamUsage, input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput)
        let status = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(size), usage)
        guard status == noErr else { throw SystemAudioTapError("Setting the IOProc's stream usage", status) }
    }

    func startDevice(_ device: AudioObjectID, _ proc: AudioDeviceIOProcID) throws {
        let status = AudioDeviceStart(device, proc)
        guard status == noErr else { throw SystemAudioTapError("Starting the aggregate device", status) }
    }

    func stopDevice(_ device: AudioObjectID, _ proc: AudioDeviceIOProcID) -> OSStatus {
        return AudioDeviceStop(device, proc)
    }

    func destroyIOProc(_ device: AudioObjectID, _ proc: AudioDeviceIOProcID) -> OSStatus {
        return AudioDeviceDestroyIOProcID(device, proc)
    }

    func destroyAggregateDevice(_ device: AudioObjectID) -> OSStatus {
        return AudioHardwareDestroyAggregateDevice(device)
    }

    func destroyTap(_ tap: AudioObjectID) -> OSStatus {
        return AudioHardwareDestroyProcessTap(tap)
    }

    /// What the listeners that are installed call, by the token Core Audio hands them as their client data. A
    /// listener is registered with Core Audio as a C function and that token, never as a block: Core Audio finds the
    /// listener to remove by comparing, and a Swift closure passed as a block is wrapped in a new block object at
    /// every call, so `AudioObjectRemovePropertyListenerBlock` matched nothing, returned no error, and every tap
    /// ever built left its listeners on the built-in output for as long as the app ran (checked on the owner's Mac).
    /// A token that is not in the table any more does nothing, so a notification that is already on its way when the
    /// listener is removed ends here.
    private final class ListenerTable: @unchecked Sendable {
        private let lock = NSLock()
        private var next: UInt = 1
        private var entries = [UInt: (queue: DispatchQueue, changed: () -> Void)]()

        func add(queue: DispatchQueue, _ changed: @escaping () -> Void) -> UInt {
            lock.lock(); defer { lock.unlock() }
            let token = next
            next += 1
            entries[token] = (queue, changed)
            return token
        }

        func remove(_ token: UInt) {
            lock.lock(); defer { lock.unlock() }
            entries[token] = nil
        }

        /// Passes the change asynchronously onto the queue the listener was installed with
        func notify(_ token: UInt) {
            lock.lock()
            let entry = entries[token]
            lock.unlock()
            guard let entry else { return }
            entry.queue.async(execute: entry.changed)
        }
    }

    private static let listeners = ListenerTable()
    /// The one function Core Audio calls for every listener, on a thread of its own; which listener it is for is
    /// the token in `clientData`
    private static let listenerProc: AudioObjectPropertyListenerProc = { _, _, _, clientData in
        CoreAudioTapHardware.listeners.notify(UInt(bitPattern: clientData))
        return noErr
    }

    func watch(_ object: AudioObjectID, _ selectors: [AudioObjectPropertySelector], queue: DispatchQueue, _ changed: @escaping () -> Void) -> TapListener? {
        let token = CoreAudioTapHardware.listeners.add(queue: queue, changed)
        var addresses = [AudioObjectPropertyAddress]()
        for selector in selectors {
            var address = CoreAudioTapHardware.address(selector)
            let status = AudioObjectAddPropertyListener(object, &address, CoreAudioTapHardware.listenerProc, UnsafeMutableRawPointer(bitPattern: token))
            if status == noErr {
                addresses.append(address)
            } else {
                RecLog.write("Audio tap: cannot watch property \(SystemAudioTapError.code(Int32(bitPattern: selector))) (\(SystemAudioTapError.code(status)))")
            }
        }
        guard !addresses.isEmpty else {
            CoreAudioTapHardware.listeners.remove(token)
            return nil
        }
        return TapListener(object: object, addresses: addresses, token: token)
    }

    func unwatch(_ listener: TapListener) {
        // First, so that nothing reaches the tap's owner any more, whatever Core Audio makes of the removal
        CoreAudioTapHardware.listeners.remove(listener.token)
        for var address in listener.addresses {
            let status = AudioObjectRemovePropertyListener(listener.object, &address, CoreAudioTapHardware.listenerProc, UnsafeMutableRawPointer(bitPattern: listener.token))
            if status != noErr {
                RecLog.write("Audio tap: a listener for property \(SystemAudioTapError.code(Int32(bitPattern: address.mSelector))) could not be removed (\(SystemAudioTapError.code(status)))")
            }
        }
    }
}
