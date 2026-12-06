//
//  RecordingMixer.swift
//  Holdfast
//

import AVFoundation
import Darwin
import Foundation
#if canImport(LAME)
import LAME
#endif

/// The audio mix that follows a video recording with system audio and a microphone, or with the process tap and its
/// backup, and what can be told about a recording an earlier run left behind by opening it. The names of the files
/// are `RecordingFileStore`'s.
///
/// Nothing here deletes or renames a file. It writes the mix to the URL it is given and says whether that file can
/// be trusted; the caller decides what happens to the files.
enum RecordingMixer {
    // MARK: - Mix

    private static let pcmSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false
    ]
    /// What the tracks are read as: 48 kHz stereo float, interleaved
    private static var trackSettings: [String: Any] {
        var settings = pcmSettings
        settings[AVSampleRateKey] = 48000
        settings[AVNumberOfChannelsKey] = 2
        return settings
    }
    static let sampleRate = 48000.0

    /// Frame index for `seconds` at `rate`, nil when non-finite or outside `Int64` range
    static func frameIndex(seconds: Double, rate: Double = sampleRate) -> Int64? {
        guard seconds.isFinite, rate.isFinite, rate > 0 else { return nil }
        let scaled = (seconds * rate).rounded()
        guard scaled.isFinite, scaled >= Double(Int64.min / 2), scaled <= Double(Int64.max / 2) else { return nil }
        return Int64(scaled)
    }

    /// One-shot synchronization gate for racing completion against a timeout or watchdog
    private final class OnceGate: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false

        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if claimed { return false }
            claimed = true
            return true
        }
    }

    /// Transfers non-Sendable AVFoundation handles or dictionaries safely across a single background-queue hop
    struct SendableBox<Value>: @unchecked Sendable {
        let value: Value
        init(_ value: Value) { self.value = value }
    }

    /// Thrown when a watchdog-guarded operation stalls. `drained` is false if the background worker was still running
    /// after the drain timeout, meaning callers must not delete or rename files it may still hold open.
    struct StallError: LocalizedError {
        let message: String
        let drained: Bool
        var errorDescription: String? { message }
    }

    /// Tracks progress of a long-running pass and triggers cancellation if no progress occurs for `limit` seconds.
    final class StallWatchdog: @unchecked Sendable {
        private let lock = NSLock()
        private var activity = DispatchTime.now().uptimeNanoseconds
        private var stalled = false
        private var stopped = false
        private var workerExited = false
        private var abandoned = false
        private var cancelAction: (() -> Void)?
        private var stallHandler: (() -> Void)?
        private var timer: DispatchSourceTimer?
        let limit: TimeInterval

        init(limit: TimeInterval = RecordingMixer.stallLimit) {
            self.limit = limit
        }

        func noteProgress() {
            lock.lock()
            activity = DispatchTime.now().uptimeNanoseconds
            lock.unlock()
        }

        var didStall: Bool {
            lock.lock(); defer { lock.unlock() }
            return stalled
        }

        func setCancelAction(_ action: (() -> Void)?) {
            lock.lock()
            let alreadyStalled = stalled
            cancelAction = action
            lock.unlock()
            if alreadyStalled { action?() }
        }

        fileprivate func start(onStall: @escaping () -> Void) {
            lock.lock()
            guard !stopped else { lock.unlock(); return }
            stallHandler = onStall
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            let interval = max(0.05, min(2.0, limit / 4))
            timer.schedule(deadline: .now() + interval, repeating: interval)
            timer.setEventHandler { [weak self] in self?.check() }
            self.timer = timer
            lock.unlock()
            timer.resume()
        }

        private func check() {
            lock.lock()
            guard !stopped, !stalled else { lock.unlock(); return }
            let now = DispatchTime.now().uptimeNanoseconds
            let idle = now > activity ? Double(now - activity) / 1_000_000_000 : 0
            guard idle > limit else { lock.unlock(); return }
            stalled = true
            let cancel = cancelAction
            let handler = stallHandler
            timer?.cancel()
            timer = nil
            lock.unlock()
            cancel?()
            handler?()
        }

        /// Stops the watchdog and returns whether a stall had already fired.
        @discardableResult
        func stop() -> Bool {
            lock.lock()
            let wasStalled = stalled
            stopped = true
            timer?.cancel()
            timer = nil
            cancelAction = nil
            stallHandler = nil
            lock.unlock()
            return wasStalled
        }

        /// Records that the worker has unwound and closed its resources; returns whether the caller already abandoned it.
        fileprivate func markWorkerExited() -> Bool {
            lock.lock(); defer { lock.unlock() }
            workerExited = true
            return abandoned
        }

        /// Marks the worker abandoned if it has not yet exited; returns true if it is still running.
        fileprivate func markAbandonedIfNotExited() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if workerExited { return false }
            abandoned = true
            return true
        }
    }

    /// Runs blocking work on a background queue (off Swift's cooperative pool) under a stall watchdog.
    /// When the watchdog fires, it invokes `cancelAction` and waits up to `drainTimeout` seconds for the worker to
    /// unwind and close open files before throwing `StallError`. If the worker is still stuck past `drainTimeout`,
    /// `StallError.drained` is false and `onAbandonedExit` runs if/when the worker eventually unwinds.
    static func runWithWatchdog<T>(
        limit: TimeInterval = stallLimit,
        drainTimeout: TimeInterval = 2,
        stallMessage: String = String(format: "Mixing made no progress for %d seconds and was given up.", Int(stallLimit)),
        onAbandonedExit: (@Sendable () -> Void)? = nil,
        _ work: @escaping @Sendable (StallWatchdog) throws -> T
    ) async throws -> T {
        let boxed: SendableBox<T> = try await withCheckedThrowingContinuation { continuation in
            let gate = OnceGate()
            let group = DispatchGroup()
            let watchdog = StallWatchdog(limit: limit)
            group.enter()
            watchdog.start {
                RecLog.write("Watchdog: \(stallMessage)")
                let waited = group.wait(timeout: .now() + drainTimeout) == .success
                let abandoned = !waited && watchdog.markAbandonedIfNotExited()
                if abandoned {
                    RecLog.write("Watchdog: worker did not unwind within \(String(format: "%.1f", drainTimeout)) s; deferring cleanup")
                }
                if gate.claim() {
                    continuation.resume(throwing: StallError(message: stallMessage, drained: !abandoned))
                }
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Result { SendableBox(try work(watchdog)) }
                let wasStalled = watchdog.stop()
                let wasAbandoned = watchdog.markWorkerExited()
                group.leave()
                if wasAbandoned {
                    onAbandonedExit?()
                } else if !wasStalled, gate.claim() {
                    continuation.resume(with: result)
                }
            }
        }
        return boxed.value
    }

    /// Runs `start(done)` and returns true if `done` fires within `timeout` seconds, or false on timeout.
    private static func waitWithTimeout(_ timeout: TimeInterval, start: @escaping (@escaping @Sendable () -> Void) -> Void) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let gate = OnceGate()
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + timeout)
            timer.setEventHandler {
                timer.cancel()
                if gate.claim() { continuation.resume(returning: false) }
            }
            timer.resume()
            start {
                timer.cancel()
                if gate.claim() { continuation.resume(returning: true) }
            }
        }
    }

    /// Closes `writer`, throwing if it hangs without completing within `timeout` seconds.
    static func finishWriting(_ writer: AVAssetWriter, timeout: TimeInterval = 120) async throws {
        let box = SendableBox(writer)
        let completed = await waitWithTimeout(timeout) { done in box.value.finishWriting { done() } }
        if !completed {
            RecLog.write("Writer finishWriting timed out after \(Int(timeout)) s")
            throw RecordingError("Closing the recording timed out.")
        }
    }

    /// The audio tracks of a recording: the system audio (the tap's, when there is a backup), the backup of the
    /// system audio, the call tap's audio, the microphone. Told by their titles (`MovieWriter.TrackTitle`); in a
    /// file without titles, one written before there were any, by their order: system audio, then microphone; with
    /// three, the tap, its backup, the microphone; with four, the tap, its backup, the call tap, the microphone.
    struct Layout {
        var system: AVAssetTrack?
        var backup: AVAssetTrack?
        var call: AVAssetTrack?
        var microphone: AVAssetTrack?

        static func read(_ tracks: [AVAssetTrack]) async throws -> Layout {
            let ordered = tracks.sorted { $0.trackID < $1.trackID }
            var layout = Layout()
            var titled = false
            for track in ordered {
                guard let title = try await RecordingMixer.title(of: track) else { continue }
                titled = true
                switch title {
                case MovieWriter.TrackTitle.system, MovieWriter.TrackTitle.tap: layout.system = track
                case MovieWriter.TrackTitle.backup: layout.backup = track
                case MovieWriter.TrackTitle.call: layout.call = track
                case MovieWriter.TrackTitle.microphone: layout.microphone = track
                default: break
                }
            }
            guard !titled else { return layout }
            switch ordered.count {
            case 1: return Layout(system: ordered[0])
            case 2: return Layout(system: ordered[0], microphone: ordered[1])
            case 3: return Layout(system: ordered[0], backup: ordered[1], microphone: ordered[2])
            case 4: return Layout(system: ordered[0], backup: ordered[1], call: ordered[2], microphone: ordered[3])
            default: return layout
            }
        }

        /// The tracks there are, in the order the writer adds them
        var all: [AVAssetTrack] { [system, backup, call, microphone].compactMap { $0 } }
    }

    /// The title a track was written with, nil when it has none
    static func title(of track: AVAssetTrack) async throws -> String? {
        for item in try await track.load(.commonMetadata) where item.commonKey == .commonKeyTitle {
            if let title = try await item.load(.stringValue) { return title }
        }
        return nil
    }

    /// What a mix did with the system audio: which source each stretch came from (`SystemAudioChoice`; empty when
    /// the recording has no backup and its system audio track is taken throughout), and whether the microphone was
    /// kept as a track of its own
    struct MixPlan {
        var segments: [SystemAudioChoice.Segment]
        var separateMicrophone: Bool
        /// How far the tap's audio was from the backup's, and so how far the mix moved it; nil without a backup
        var alignment: SystemAudioAlignment.Measurement?
        /// The stretches, on the mix's timeline, in which the call tap's audio was added to the backup's: those not
        /// the tap's in which the call tap has sound. Empty for a recording without a call tap, without a call, or
        /// whose tap was alive wherever the call tap has sound: the call tap's track then has no part in the mix.
        var callStretches = [(start: Double, end: Double)]()
        /// How far the call tap's audio was from the tap's; nil when the call tap's track has no sound to go by
        var callAlignment: SystemAudioAlignment.Measurement?
        /// What "Level Voices" did: each side's loudness and gain and the limiter's work; nil when the mix is the
        /// plain sum of the tracks
        var leveling: VoiceLeveling.Applied?

        /// The sources of the system audio from `start` to `end` seconds
        func sources(from start: Double, to end: Double) -> Set<SystemAudioChoice.Source> {
            guard !segments.isEmpty else { return [.tap] }
            return Set(segments.filter { $0.end > start && $0.start < end }.map(\.source))
        }
    }

    /// Writes `source` to `output` in one pass: the video samples are copied as they are, and the audio tracks are
    /// mixed into one track encoded with `audioSettings`. With the process tap's backup on a track of its own, the
    /// system audio is the tap's or the backup's stretch by stretch, never both (`SystemAudioChoice`, from the tap's
    /// recorded `tapSpans`, nil when they are not known), with the tap's audio moved onto the backup's timeline by
    /// what the two tracks' sound says they are apart (`SystemAudioAlignment`; not moved when that cannot be
    /// measured). Where the system audio is not the tap's and the call tap's track has sound, that is added to the
    /// backup's: the backup never has call audio and the call tap has nothing else, so the two together are what
    /// the tap would have held. It is moved onto the same timeline by what it is apart from the tap's audio. A
    /// recording whose tap was alive wherever the call tap has sound is mixed without the call tap's track.
    /// With `separateMicrophone` the microphone is not mixed in but copied as a second audio track.
    /// With `levelVoices` each side (the system audio as the mix takes it, the microphone) is first measured over the
    /// whole recording and gets one gain towards `VoiceLeveling.target`, and their sum goes through `PeakLimiter`;
    /// not with the microphone kept apart, whose track is copied as it was recorded. Without it the mix is the plain
    /// sum of the tracks. `progress` gets a value from 0 to 1, on a background queue. `source` is
    /// only read. Returns what was done with the system audio; when this throws, `output` is missing or incomplete.
    @discardableResult
    static func mix(source: URL, output: URL, fileType: AVFileType, audioSettings: [String: Any], tapSpans: TapSpans? = nil,
                    separateMicrophone: Bool = false, levelVoices: Bool = false, progress: @escaping (Double) -> Void) async throws -> MixPlan {
        let asset = AVURLAsset(url: source)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard let videoTrack = videoTracks.first, videoTracks.count == 1 else { throw RecordingError("The recording has no video track.") }
        let layout = try await Layout.read(audioTracks)
        guard audioTracks.count > 1, let system = layout.system, layout.backup != nil || layout.microphone != nil else {
            throw RecordingError("The recording does not have two audio tracks to mix.")
        }
        let separate = separateMicrophone && layout.backup != nil && layout.microphone != nil
        let duration = try await asset.load(.duration)
        let seconds = CMTimeGetSeconds(duration)
        guard seconds.isFinite, seconds > 0 else { throw RecordingError("The recording is empty.") }
        let transform = try await videoTrack.load(.preferredTransform)
        guard let videoFormat = try await videoTrack.load(.formatDescriptions).first else { throw RecordingError("The video track has no format.") }

        // Which source of the system audio each stretch takes
        var plan = MixPlan(segments: [], separateMicrophone: separate)
        var tapGain: GainCurve?
        // How many frames earlier the tap's audio goes into the mix than it is in its track
        var tapShift: Int64 = 0
        // The call tap's track, when the mix takes anything from it, and how many frames earlier it goes in
        var call: AVAssetTrack?
        var callShift: Int64 = 0
        if let backup = layout.backup {
            let chosen = try await choose(tap: system, backup: backup, call: layout.call, in: asset, spans: tapSpans)
            plan.segments = chosen.segments
            plan.alignment = chosen.alignment
            plan.callStretches = chosen.callStretches
            plan.callAlignment = chosen.callAlignment
            tapShift = Int64(((chosen.alignment.offset ?? 0) * sampleRate).rounded())
            callShift = tapShift + Int64(((chosen.callAlignment?.offset ?? 0) * sampleRate).rounded())
            tapGain = SystemAudioChoice.tapGain(for: plan.segments)
            RecLog.write("System audio alignment: " + chosen.alignment.text)
            RecLog.write("System audio in the mix: " + SystemAudioChoice.summary(plan.segments) + (tapSpans == nil ? " (the tap's spans were not known: it counts as alive throughout)" : ""))
            if let measured = chosen.callAlignment {
                RecLog.write("Call audio alignment: " + SystemAudioAlignment.callText(measured))
                RecLog.write("Call audio in the mix: " + SystemAudioChoice.callSummary(plan.callStretches))
            }
            if !plan.callStretches.isEmpty { call = layout.call }
        }

        // Up to the end of the longest track that goes into the mix
        var end = 0.0
        for track in [system, layout.backup, call, separate ? nil : layout.microphone].compactMap({ $0 }) {
            // A tap's track where the mix has it
            let moved = track === system ? Double(tapShift) / sampleRate : track === call ? Double(callShift) / sampleRate : 0
            let trackEnd = CMTimeGetSeconds(try await track.load(.timeRange).end)
            if trackEnd.isFinite { end = max(end, trackEnd - moved) }
        }
        guard let frames = frameIndex(seconds: end), frames >= 0 else {
            throw RecordingError("The recording has no valid audio length.")
        }

        // How loud each side is, and with that its gain; the microphone kept apart is copied, not mixed
        var leveling: VoiceLeveling.Applied?
        if levelVoices && !separate {
            let measured = try await loudness(of: asset, system: system, backup: layout.backup, call: call, microphone: layout.microphone, tapShift: tapShift,
                                              callShift: callShift, tapGain: tapGain, frames: frames)
            leveling = VoiceLeveling.Applied(system: VoiceLeveling.Side(measured.system), microphone: measured.microphone.map { VoiceLeveling.Side($0) })
        }
        let systemScale = leveling?.system.factor ?? 1
        let microphoneScale = leveling?.microphone?.factor ?? 1

        let reader = try AVAssetReader(asset: asset)
        // No output settings: the compressed frames are handed over as they are in the file
        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else { throw RecordingError("The recording cannot be read for mixing.") }
        reader.add(videoOutput)
        var parts = [MixedAudio.Part]()
        func pcm(_ track: AVAssetTrack, earlier: Int64 = 0) throws -> TrackPCM {
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: trackSettings)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw RecordingError("The recording cannot be read for mixing.") }
            reader.add(output)
            return TrackPCM(output, earlier: earlier)
        }
        parts.append(MixedAudio.Part(track: try pcm(system, earlier: tapShift), gain: tapGain, complement: false, scale: systemScale))
        if let backup = layout.backup { parts.append(MixedAudio.Part(track: try pcm(backup), gain: tapGain, complement: true, scale: systemScale)) }
        // The call tap's audio wherever the backup is taken, with the same fades: there the two add up to the tap's
        if let call { parts.append(MixedAudio.Part(track: try pcm(call, earlier: callShift), gain: tapGain, complement: true, scale: systemScale)) }
        var microphoneOutput: AVAssetReaderTrackOutput?
        var microphoneFormat: CMFormatDescription?
        if let microphone = layout.microphone {
            if separate {
                let output = AVAssetReaderTrackOutput(track: microphone, outputSettings: nil)
                output.alwaysCopiesSampleData = false
                guard reader.canAdd(output) else { throw RecordingError("The recording cannot be read for mixing.") }
                reader.add(output)
                microphoneOutput = output
                microphoneFormat = try await microphone.load(.formatDescriptions).first
            } else {
                parts.append(MixedAudio.Part(track: try pcm(microphone), gain: nil, complement: false, scale: microphoneScale))
            }
        }
        guard let mixed = MixedAudio(parts: parts, frames: frames, limiter: leveling == nil ? nil : PeakLimiter(rate: sampleRate)) else {
            throw RecordingError("The audio could not be mixed.")
        }

        let writer = try AVAssetWriter(outputURL: output, fileType: fileType)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormat)
        videoInput.expectsMediaDataInRealTime = false
        videoInput.transform = transform
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        audioInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput), writer.canAdd(audioInput) else { throw RecordingError("The mixed recording cannot be written in this format.") }
        writer.add(videoInput)
        writer.add(audioInput)
        var pairs: [CopyPair] = [
            CopyPair(next: { videoOutput.copyNextSampleBuffer() }, input: videoInput, failed: { false }),
            CopyPair(next: { mixed.next() }, input: audioInput, failed: { mixed.failed }),
        ]
        if let microphoneOutput {
            audioInput.metadata = [MovieWriter.titleItem(MovieWriter.TrackTitle.system)]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: microphoneFormat)
            input.expectsMediaDataInRealTime = false
            input.metadata = [MovieWriter.titleItem(MovieWriter.TrackTitle.microphone)]
            guard writer.canAdd(input) else { throw RecordingError("The mixed recording cannot be written in this format.") }
            writer.add(input)
            pairs.append(CopyPair(next: { microphoneOutput.copyNextSampleBuffer() }, input: input, failed: { false }))
        }

        guard reader.startReading() else { throw reader.error ?? RecordingError("The recording could not be read.") }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw writer.error ?? RecordingError("The mixed recording could not be created.")
        }
        writer.startSession(atSourceTime: .zero)

        let progressTracker = ProgressTracker(seconds: seconds, progress: progress)
        let copied = await copy(pairs, reader: reader, writer: writer) { buffer, index in
            guard index == 0 else { return }
            progressTracker.update(buffer.presentationTimeStamp)
        }
        // Every state but "completed" is a failure: failed, cancelled, and anything unexpected
        guard copied == nil, reader.status == .completed, !mixed.failed else {
            let error = writer.error ?? reader.error
            reader.cancelReading()
            writer.cancelWriting()
            throw error ?? RecordingError(copied ?? "Mixing the audio tracks was interrupted.")
        }
        guard writer.status == .writing else {
            throw writer.error ?? RecordingError("The mixed recording could not be written.")
        }
        try await finishWriting(writer)
        guard writer.status == .completed else {
            throw writer.error ?? RecordingError("The mixed recording could not be closed.")
        }
        if var applied = leveling {
            applied.limiterReduction = mixed.limiterReduction
            plan.leveling = applied
            RecLog.write("Level Voices: " + applied.text)
        }
        progress(1)
        return plan
    }

    /// The loudness of each side of a recording over its whole length, as the mix takes them: the system audio from
    /// the tap (moved by `tapShift`), its backup and, when the mix takes it (`call`, moved by `callShift`), the call
    /// tap by `tapGain`, and the microphone. One pass over the tracks, a piece at a time, off the cooperative pool.
    private static func loudness(of asset: AVAsset, system: AVAssetTrack, backup: AVAssetTrack?, call: AVAssetTrack?, microphone: AVAssetTrack?, tapShift: Int64,
                                 callShift: Int64, tapGain: GainCurve?, frames: Int64) async throws -> (system: LoudnessMeter.Reading, microphone: LoudnessMeter.Reading?) {
        let handles = SendableBox((asset: asset, system: system, backup: backup, call: call, microphone: microphone, tapGain: tapGain))
        return try await runWithWatchdog { watchdog in
            let (asset, system, backup, call, microphone, tapGain) = handles.value
            let reader = try AVAssetReader(asset: asset)
            func pcm(_ track: AVAssetTrack, earlier: Int64 = 0) throws -> TrackPCM {
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: trackSettings)
                output.alwaysCopiesSampleData = false
                guard reader.canAdd(output) else { throw RecordingError("The audio cannot be read to measure its loudness.") }
                reader.add(output)
                return TrackPCM(output, earlier: earlier)
            }
            var systemParts = [MixedAudio.Part(track: try pcm(system, earlier: tapShift), gain: tapGain, complement: false)]
            if let backup { systemParts.append(MixedAudio.Part(track: try pcm(backup), gain: tapGain, complement: true)) }
            if let call { systemParts.append(MixedAudio.Part(track: try pcm(call, earlier: callShift), gain: tapGain, complement: true)) }
            let microphoneParts = try microphone.map { [MixedAudio.Part(track: try pcm($0), gain: nil, complement: false)] }
            guard let systemSum = MixedAudio(parts: systemParts, frames: frames) else { throw RecordingError("The audio cannot be read to measure its loudness.") }
            var microphoneSum: MixedAudio?
            if let microphoneParts {
                guard let sum = MixedAudio(parts: microphoneParts, frames: frames) else { throw RecordingError("The audio cannot be read to measure its loudness.") }
                microphoneSum = sum
            }
            guard reader.startReading() else { throw reader.error ?? RecordingError("The audio cannot be read to measure its loudness.") }
            let readerBox = SendableBox(reader)
            watchdog.setCancelAction { readerBox.value.cancelReading() }
            defer { watchdog.setCancelAction(nil) }
            let measured = try readings(system: systemSum, microphone: microphoneSum, watchdog: watchdog)
            guard reader.status == .completed else { throw reader.error ?? RecordingError("The audio cannot be read to measure its loudness.") }
            return measured
        }
    }

    /// The loudness of two sums read to their ends: the system audio's and, when there is one, the microphone's
    private static func readings(system: MixedAudio, microphone: MixedAudio?, watchdog: StallWatchdog? = nil) throws -> (system: LoudnessMeter.Reading, microphone: LoudnessMeter.Reading?) {
        var systemMeter = LoudnessMeter(rate: sampleRate, channels: 2)
        var microphoneMeter = LoudnessMeter(rate: sampleRate, channels: 2)
        // Piece by piece from both, so that neither track is read far ahead of the other
        var more = true
        while more {
            if watchdog?.didStall == true {
                throw RecordingError(String(format: "Measuring loudness made no progress for %d seconds and was given up.", Int(stallLimit)))
            }
            more = system.sum { systemMeter.add($0, frames: $1) }
            if let microphone, microphone.sum({ microphoneMeter.add($0, frames: $1) }) { more = true }
            watchdog?.noteProgress()
        }
        return (systemMeter.reading, microphone == nil ? nil : microphoneMeter.reading)
    }

    /// What `choose` decides about the system audio of a recording made with the tap
    private struct Chosen {
        var segments: [SystemAudioChoice.Segment]
        var alignment: SystemAudioAlignment.Measurement
        /// Where the call tap's audio is added (`MixPlan.callStretches`), and how far it is from the tap's; the
        /// latter nil when the recording has no call tap's track or that track has no sound
        var callStretches = [(start: Double, end: Double)]()
        var callAlignment: SystemAudioAlignment.Measurement?
    }

    /// Which source each stretch of the system audio takes, from the tap's spans and the levels of the tap's and the
    /// backup's tracks, and how far apart the two tracks hold the same sound (not measured without `align`: then the
    /// stretches are on the timeline of the tracks as they are). With a call tap's track (`call`) that has sound:
    /// how far its audio is from the tap's, which hold it alike while both run, and the stretches in which it is
    /// added to the backup's. A call tap's track without sound changes nothing.
    private static func choose(tap: AVAssetTrack, backup: AVAssetTrack, call: AVAssetTrack?, in asset: AVAsset, spans: TapSpans?,
                               align: Bool = true) async throws -> Chosen {
        let tapEnd = CMTimeGetSeconds(try await tap.load(.timeRange).end)
        let backupEnd = CMTimeGetSeconds(try await backup.load(.timeRange).end)
        let end = max(tapEnd.isFinite ? tapEnd : 0, backupEnd.isFinite ? backupEnd : 0)
        let handles = SendableBox((tap: tap, backup: backup, call: call, asset: asset, spans: spans))
        return try await runWithWatchdog { watchdog in
            let (tap, backup, call, asset, spans) = handles.value
            let tapLevels = try blockLevels(of: tap, in: asset, maxSeconds: end, watchdog: watchdog)
            let backupLevels = try blockLevels(of: backup, in: asset, maxSeconds: end, watchdog: watchdog)
            var alignment = SystemAudioAlignment.Measurement.none
            if align {
                alignment = try SystemAudioAlignment.measure(tap: tapLevels, backup: backupLevels, duration: end, rate: sampleRate) { source, first, count in
                    watchdog.noteProgress()
                    return try samples(of: source == .tap ? tap : backup, in: asset, from: first, count: count, watchdog: watchdog)
                }
            }
            var callLevels = [Float]()
            var callAlignment: SystemAudioAlignment.Measurement?
            if let call {
                let levels = try blockLevels(of: call, in: asset, maxSeconds: end, watchdog: watchdog)
                if levels.contains(where: { $0 > SystemAudioChoice.signal }) {
                    callLevels = levels
                    var measured = SystemAudioAlignment.Measurement.none
                    if align {
                        // The call tap's track in the tap's place, the tap's in the backup's: how much later the call
                        // tap has the sound than the tap. The windows are spread over the call, not over the recording.
                        measured = try SystemAudioAlignment.measure(tap: levels, backup: tapLevels, duration: end, rate: sampleRate,
                                                                    within: SystemAudioAlignment.extent(of: levels)) { source, first, count in
                            watchdog.noteProgress()
                            return try samples(of: source == .tap ? call : tap, in: asset, from: first, count: count, watchdog: watchdog)
                        }
                    }
                    callAlignment = measured
                }
            }
            let offset = alignment.offset ?? 0, callOffset = callAlignment?.offset ?? 0
            let segments = SystemAudioChoice.plan(tap: tapLevels, backup: backupLevels, spans: spans, duration: end, offset: offset, call: callLevels, callOffset: callOffset)
            let stretches = SystemAudioChoice.callStretches(segments, call: callLevels, shift: offset + callOffset)
            return Chosen(segments: segments, alignment: alignment, callStretches: stretches, callAlignment: callAlignment)
        }
    }

    /// `count` frames of a track from frame `first` on (which may be before its start), the two channels added up
    /// to one, each buffer at its own time; silence where the track has nothing
    private static func samples(of track: AVAssetTrack, in asset: AVAsset, from first: Int64, count: Int, watchdog: StallWatchdog? = nil) throws -> [Float] {
        var mono = [Float](repeating: 0, count: max(0, count))
        let start = max(0, first), end = first + Int64(count)
        guard end > start else { return mono }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: trackSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw RecordingError("The audio cannot be read to compare its sources.") }
        reader.add(output)
        let scale = CMTimeScale(sampleRate)
        reader.timeRange = CMTimeRange(start: CMTime(value: start, timescale: scale), duration: CMTime(value: end - start, timescale: scale))
        guard reader.startReading() else { throw reader.error ?? RecordingError("The audio cannot be read to compare its sources.") }
        let readerBox = SendableBox(reader)
        watchdog?.setCancelAction { readerBox.value.cancelReading() }
        defer { watchdog?.setCancelAction(nil) }
        var incoming = [Float]()
        while let buffer = output.copyNextSampleBuffer() {
            if watchdog?.didStall == true {
                reader.cancelReading()
                throw RecordingError("Comparing audio sources timed out.")
            }
            watchdog?.noteProgress()
            guard let frames = TrackPCM.copy(buffer, into: &incoming) else { continue }
            guard let ptsFrame = frameIndex(seconds: CMTimeGetSeconds(buffer.presentationTimeStamp)) else { continue }
            let at = ptsFrame - first
            for frame in 0..<frames {
                let index = at + Int64(frame)
                if index >= 0 && index < Int64(count) { mono[Int(index)] = incoming[frame * 2] + incoming[frame * 2 + 1] }
            }
        }
        guard reader.status == .completed else { throw reader.error ?? RecordingError("The audio cannot be read to compare its sources.") }
        return mono
    }

    /// The RMS level of a track, all channels, every `SystemAudioChoice.block` seconds from the start of the file
    static func blockLevels(of track: AVAssetTrack, in asset: AVAsset, maxSeconds: Double? = nil, watchdog: StallWatchdog? = nil) throws -> [Float] {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: trackSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw RecordingError("The audio cannot be read to choose its sources.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? RecordingError("The audio cannot be read to choose its sources.") }
        let readerBox = SendableBox(reader)
        watchdog?.setCancelAction { readerBox.value.cancelReading() }
        defer { watchdog?.setCancelAction(nil) }
        var levels = BlockLevels(rate: sampleRate, maxSeconds: maxSeconds)
        var samples = [Float]()
        while let buffer = output.copyNextSampleBuffer() {
            if watchdog?.didStall == true {
                reader.cancelReading()
                throw RecordingError("Reading audio levels timed out.")
            }
            watchdog?.noteProgress()
            guard let count = TrackPCM.copy(buffer, into: &samples) else { continue }
            guard let first = frameIndex(seconds: CMTimeGetSeconds(buffer.presentationTimeStamp)) else { continue }
            samples.withUnsafeBufferPointer { levels.add($0, frames: count, channels: 2, at: first) }
        }
        guard reader.status == .completed else { throw reader.error ?? RecordingError("The audio cannot be read to choose its sources.") }
        return levels.finish()
    }

    /// How long the copy may go without moving a single sample before it is given up
    static let stallLimit: TimeInterval = 60

    /// One source/destination pair for `copy`
    private struct CopyPair: @unchecked Sendable {
        let next: () -> CMSampleBuffer?
        let input: AVAssetWriterInput
        let failed: () -> Bool
    }

    /// Monotonic progress reporter owned by the serial copy queue
    private final class ProgressTracker: @unchecked Sendable {
        private let seconds: Double
        private let progress: (Double) -> Void
        private var lastPercent = -1

        init(seconds: Double, progress: @escaping (Double) -> Void) {
            self.seconds = seconds
            self.progress = progress
        }

        func update(_ pts: CMTime) {
            let time = CMTimeGetSeconds(pts)
            guard time.isFinite, seconds > 0 else { return }
            let percent = Int(max(0, min(1, time / seconds)) * 100)
            // Video samples come in decoding order, so their times do not only go up
            if percent > lastPercent {
                lastPercent = percent
                progress(Double(percent) / 100)
            }
        }
    }

    /// What the copy and its watchdog share: they run on different queues
    private final class CopyState: @unchecked Sendable {
        private let lock = NSLock()
        private var stopping = false
        private var result: String??
        private var activity = DispatchTime.now().uptimeNanoseconds
        private let continuation: CheckedContinuation<String?, Never>

        init(_ continuation: CheckedContinuation<String?, Never>) { self.continuation = continuation }

        /// Whether the copy has ended or been asked to stop by the watchdog
        var isOver: Bool {
            lock.lock(); defer { lock.unlock() }
            return stopping || result != nil
        }

        func noteActivity() {
            lock.lock(); defer { lock.unlock() }
            activity = DispatchTime.now().uptimeNanoseconds
        }

        var idleSeconds: Double {
            lock.lock(); defer { lock.unlock() }
            let now = DispatchTime.now().uptimeNanoseconds
            return now > activity ? Double(now - activity) / 1_000_000_000 : 0
        }

        /// Signals the copy queue to stop appending before resuming the caller. Returns true for the first caller.
        func requestStop() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if stopping || result != nil { return false }
            stopping = true
            return true
        }

        /// Ends the wait with `failure` (nil for success). Only the first call counts; returns whether this was it.
        @discardableResult
        func end(_ failure: String?) -> Bool {
            lock.lock()
            let first = result == nil
            if first {
                stopping = true
                result = .some(failure)
            }
            lock.unlock()
            if first { continuation.resume(returning: failure) }
            return first
        }
    }

    /// Bookkeeping owned exclusively by the serial `Holdfast.mix` queue
    private final class QueueCopyState: @unchecked Sendable {
        var remaining: Int
        var ended: [Bool]

        init(count: Int) {
            remaining = count
            ended = [Bool](repeating: false, count: count)
        }
    }

    /// Moves every sample of each source (a reader output, the mixed audio) to its writer input. Returns nil when all of them have reached
    /// their end, and what went wrong otherwise: at once when an append fails or a source reports failure, and from a watchdog when the writer
    /// or the reader has failed or no sample has moved for `stallLimit` seconds. The copy runs on one serial queue,
    /// which owns its bookkeeping. The watchdog runs on another, because a read that hangs would hold up the first;
    /// without it a writer that stops asking for data would leave the caller waiting for ever. Before returning on
    /// failure, the copy queue is drained (bounded by a short grace window) so the caller can cancel the writer safely.
    private static func copy(_ pairs: [CopyPair], reader: AVAssetReader, writer: AVAssetWriter, each: @escaping @Sendable (CMSampleBuffer, Int) -> Void) async -> String? {
        let queue = DispatchQueue(label: "Holdfast.mix")
        let watchdogQueue = DispatchQueue(label: "Holdfast.mix.watchdog")
        let watchdog = DispatchSource.makeTimerSource(queue: watchdogQueue)
        let readerBox = SendableBox(reader)
        let writerBox = SendableBox(writer)
        let failure = await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            let state = CopyState(continuation)
            let queueState = QueueCopyState(count: pairs.count)
            // On the copy queue
            @Sendable func finishPair(_ index: Int, failure: String?) {
                // Once the wait is over the caller owns the writer (and may be cancelling it): hands off
                guard !state.isOver else { return }
                if !queueState.ended[index] {
                    queueState.ended[index] = true
                    if failure == nil {
                        pairs[index].input.markAsFinished()
                    }
                    queueState.remaining -= 1
                }
                if let failure = failure {
                    readerBox.value.cancelReading()
                    state.end(failure)
                } else if queueState.remaining == 0 {
                    state.end(nil)
                }
            }
            for (index, pair) in pairs.enumerated() {
                pair.input.requestMediaDataWhenReady(on: queue) {
                    while !queueState.ended[index] && !state.isOver && pair.input.isReadyForMoreMediaData {
                        guard let buffer = pair.next() else {
                            let failure = pair.failed() ? "The audio could not be mixed." : nil
                            finishPair(index, failure: failure)
                            return
                        }
                        guard !state.isOver else { return }
                        guard pair.input.append(buffer) else {
                            finishPair(index, failure: "The mixed recording could not be written.")
                            return
                        }
                        state.noteActivity()
                        each(buffer, index)
                    }
                }
            }
            watchdog.schedule(deadline: .now() + 2, repeating: 2)
            watchdog.setEventHandler {
                guard !state.isOver else { return }
                var problem: String?
                var stalled = false
                if writerBox.value.status == .failed {
                    problem = "The mixed recording could not be written."
                } else if readerBox.value.status == .failed {
                    problem = "The recording could not be read."
                } else if state.idleSeconds > stallLimit {
                    problem = String(format: "Mixing made no progress for %d seconds and was given up.", Int(stallLimit))
                    stalled = true
                }
                guard let problem, state.requestStop() else { return }
                RecLog.write("Mix watchdog: \(problem) writer: \(String(describing: writerBox.value.error)), reader: \(String(describing: readerBox.value.error))")
                if stalled {
                    // Unblock a read that is wedged on the copy queue
                    readerBox.value.cancelReading()
                }
                // Let any in-flight callback on `queue` finish before resuming the caller (which calls cancelWriting)
                queue.async {
                    if !stalled { readerBox.value.cancelReading() }
                    state.end(problem)
                }
                // Last-resort fallback if `queue` stays wedged inside a CoreMedia call
                watchdogQueue.asyncAfter(deadline: .now() + 2) {
                    readerBox.value.cancelReading()
                    state.end(problem)
                }
            }
            watchdog.resume()
        }
        watchdog.cancel()
        // Wait briefly for `queue` to finish its active block before returning so `mix()` never races `cancelWriting()`
        if failure != nil {
            await drainQueue(queue, timeout: 2)
        }
        return failure
    }

    /// Waits for `queue` to finish any currently running block, bounded by `timeout` seconds.
    private static func drainQueue(_ queue: DispatchQueue, timeout: TimeInterval) async {
        _ = await waitWithTimeout(timeout) { done in queue.async { done() } }
    }

    // MARK: - The two files of a .qma package

    /// One of the two audio files of a .qma package, to be read as a track of a mix: 48 kHz stereo by the frame,
    /// whatever rate and channels the file has
    private struct PackageFile {
        let url: URL
        let asset: AVURLAsset
        let track: AVAssetTrack
        /// How long the file says it is, in seconds
        let seconds: Double

        init(_ url: URL) async throws {
            let file = try AVAudioFile(forReading: url)
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .audio).first, file.processingFormat.sampleRate > 0 else {
                throw RecordingError(String(format: "The file %@ has no audio to mix.", url.lastPathComponent))
            }
            self.url = url
            self.asset = asset
            self.track = track
            seconds = Double(file.length) / file.processingFormat.sampleRate
        }

        /// A reader of the file, not started yet, and the file as a track of a mix
        func open() throws -> (reader: AVAssetReader, pcm: TrackPCM) {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: trackSettings)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw RecordingError(String(format: "The file %@ cannot be read for mixing.", url.lastPathComponent)) }
            reader.add(output)
            return (reader, TrackPCM(output))
        }
    }

    /// Mixes the system audio and microphone files of a .qma package, each at its volume, into the audio file
    /// `output` (written with `settings`), up to the end of the longer file: the microphone file runs on past the
    /// system audio by what the stop padded it with. The mix is the sum the mix of a video recording makes
    /// (`MixedAudio`): the two files are the two sides of the recording. With `levelVoices` each file is first
    /// measured over its whole length and gets one gain towards `VoiceLeveling.target`, its volume on top of that,
    /// and the sum goes through `PeakLimiter`; what was done is returned and logged. Without it the mix is the plain
    /// sum of the two files at their volumes, and nil is returned. Returns once `output` is closed, as long as the
    /// longer file and in step with both (`checkTiming`); throws otherwise, and `output` is then incomplete or
    /// wrong. The rendering runs on a queue of its own.
    @discardableResult
    static func mixPackage(system: URL, microphone: URL, volumes: (system: Float, microphone: Float), levelVoices: Bool = false, to output: URL,
                           settings: [String: Any], onAbandonedExit: (@Sendable () -> Void)? = nil) async throws -> VoiceLeveling.Applied? {
        let files = [try await PackageFile(system), try await PackageFile(microphone)]
        let levels = [volumes.system, volumes.microphone]
        let box = SendableBox((files: files, settings: settings))
        // Reading and writing block for as long as they take, so on a thread of their own under a stall watchdog
        return try await runWithWatchdog(onAbandonedExit: onAbandonedExit) { watchdog in
            try render(box.value.files, volumes: levels, levelVoices: levelVoices, to: output, settings: box.value.settings, watchdog: watchdog)
        }
    }

    /// What "Level Voices" gives each side of a .qma package: the loudness of its system audio and microphone files,
    /// each over its whole length as it was recorded, and the gain that follows from it. The mix of the package
    /// (`mixPackage`) uses the same, and the player plays the two files at these gains.
    static func packageLeveling(system: URL, microphone: URL) async throws -> VoiceLeveling.Applied {
        let files = [try await PackageFile(system), try await PackageFile(microphone)]
        let box = SendableBox(files)
        return try await runWithWatchdog { watchdog in
            try leveling(of: box.value, frames: mixFrames(of: box.value), watchdog: watchdog)
        }
    }

    /// The length of a package's mix in frames: that of its longer file
    private static func mixFrames(of files: [PackageFile]) -> Int64 {
        let longest = files.map(\.seconds).filter(\.isFinite).max() ?? 0
        return max(0, frameIndex(seconds: longest) ?? 0)
    }

    /// Each side of a package measured by itself, one pass over both files
    private static func leveling(of files: [PackageFile], frames: Int64, watchdog: StallWatchdog? = nil) throws -> VoiceLeveling.Applied {
        let failure = RecordingError("The audio cannot be read to measure its loudness.")
        guard files.count == 2 else { throw failure }
        let opened = try files.map { try $0.open() }
        let sums = opened.map { MixedAudio(parts: [MixedAudio.Part(track: $0.pcm, gain: nil, complement: false)], frames: frames) }
        guard let systemSum = sums[0], let microphoneSum = sums[1] else { throw failure }
        for file in opened {
            guard file.reader.startReading() else {
                opened.forEach { $0.reader.cancelReading() }
                throw file.reader.error ?? failure
            }
        }
        let readersBox = SendableBox(opened.map(\.reader))
        watchdog?.setCancelAction { readersBox.value.forEach { $0.cancelReading() } }
        defer { watchdog?.setCancelAction(nil) }
        let measured = try readings(system: systemSum, microphone: microphoneSum, watchdog: watchdog)
        for file in opened where file.reader.status != .completed {
            opened.forEach { $0.reader.cancelReading() }
            throw file.reader.error ?? failure
        }
        return VoiceLeveling.Applied(system: VoiceLeveling.Side(measured.system), microphone: measured.microphone.map { VoiceLeveling.Side($0) })
    }

    /// The package mix itself (`mixPackage`), which blocks while it reads and writes
    private static func render(_ files: [PackageFile], volumes: [Float], levelVoices: Bool, to output: URL, settings: [String: Any], watchdog: StallWatchdog? = nil) throws -> VoiceLeveling.Applied? {
        let failure = RecordingError("The audio could not be mixed.")
        guard files.count == 2, volumes.count == 2, let longer = files.max(by: { $0.seconds < $1.seconds }),
              let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(MixedAudio.chunk)) else { throw failure }
        let frames = mixFrames(of: files)
        var applied: VoiceLeveling.Applied?
        if levelVoices { applied = try leveling(of: files, frames: frames, watchdog: watchdog) }
        // Each file's level in the mix: its volume, and with "Level Voices" its side's gain as well
        let scales = [volumes[0] * (applied?.system.factor ?? 1), volumes[1] * (applied?.microphone?.factor ?? 1)]
        let opened = try files.map { try $0.open() }
        let parts = zip(opened, scales).map { MixedAudio.Part(track: $0.pcm, gain: nil, complement: false, scale: $1) }
        guard let mixed = MixedAudio(parts: parts, frames: frames, limiter: applied == nil ? nil : PeakLimiter(rate: sampleRate)) else { throw failure }
        let outputFile = try AVAudioFile(forWriting: output, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        var outputClosed = false
        defer { if !outputClosed { outputFile.close() } }
        for file in opened {
            guard file.reader.startReading() else {
                opened.forEach { $0.reader.cancelReading() }
                throw file.reader.error ?? failure
            }
        }
        let readersBox = SendableBox(opened.map(\.reader))
        watchdog?.setCancelAction { readersBox.value.forEach { $0.cancelReading() } }
        defer { watchdog?.setCancelAction(nil) }
        var writing: Error?
        let capacity = Int(buffer.frameCapacity)
        // Piece by piece as the mix makes them, each written with its two channels apart
        while writing == nil, mixed.piece({ samples, count, _ in
            if watchdog?.didStall == true {
                writing = RecordingError(String(format: "Mixing made no progress for %d seconds and was given up.", Int(stallLimit)))
                return
            }
            guard let data = buffer.floatChannelData else {
                writing = failure
                return
            }
            var written = 0
            while written < count && writing == nil {
                let part = min(capacity, count - written)
                for frame in 0..<part {
                    data[0][frame] = samples[(written + frame) * 2]
                    data[1][frame] = samples[(written + frame) * 2 + 1]
                }
                buffer.frameLength = AVAudioFrameCount(part)
                do {
                    try outputFile.write(from: buffer)
                } catch {
                    writing = error
                }
                written += part
            }
            watchdog?.noteProgress()
        }) {}
        // Closed here, not when it is released, so that a file that could not be finished fails the checks below
        outputClosed = true
        outputFile.close()
        if let writing {
            opened.forEach { $0.reader.cancelReading() }
            throw writing
        }
        for file in opened where file.reader.status != .completed {
            opened.forEach { $0.reader.cancelReading() }
            throw file.reader.error ?? failure
        }
        watchdog?.noteProgress()
        try verifyConversion(source: longer.url, output: output)
        try checkTiming(of: output, sources: zip(files, scales).map { (url: $0.url, volume: $1) }, limited: applied != nil)
        applied?.limiterReduction = mixed.limiterReduction
        if let applied { RecLog.write("Level Voices: " + applied.text) }
        return applied
    }

    /// The system audio of a sound-only recording made with the process tap, from its two files: the tap's (`tap`)
    /// and the backup's (`backup`), each stretch from the source `SystemAudioChoice` takes (`spans` where the tap
    /// delivered, nil when not known), the tap's moved onto the backup's timeline by what `SystemAudioAlignment`
    /// measures between them, written to `output` with `settings`, as long as the longer file. With the call tap's
    /// file (`call`) its audio is added to the backup's wherever the tap is not the source and it has sound, moved
    /// by what it is apart from the tap's, as in the mix of a video; a call tap's file that is missing, does not
    /// open or has no sound there changes nothing. Returns the stretches; throws, leaving `output` incomplete, when
    /// it cannot be written or is not as long as the longer of the tap's and the backup's files. Blocks while it renders, so not on the main thread.
    @discardableResult
    static func mergeSystemAudio(tap: URL, backup: URL, call: URL? = nil, spans: TapSpans?, to output: URL, settings: [String: Any], watchdog: StallWatchdog? = nil) throws -> [SystemAudioChoice.Segment] {
        var files = try [tap, backup].map { try AVAudioFile(forReading: $0) }
        var sourceURLs = [tap, backup]
        let format = files[0].processingFormat
        guard files[1].processingFormat == format, format.channelCount > 0, !format.isInterleaved else {
            throw RecordingError("The two system audio files are not in the same format.")
        }
        // The call tap's file is a help, never a reason to fail: one that cannot be used is left out
        if let call, let file = try? AVAudioFile(forReading: call), file.processingFormat == format {
            files.append(file)
            sourceURLs.append(call)
        }
        let readBuffers = try files.map { _ in try require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)) }
        let scratch = try require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
        let stallError = RecordingError(String(format: "Merging system audio made no progress for %d seconds and was given up.", Int(stallLimit)))
        // The levels, then the plan
        var levels = [[Float]]()
        for (file, buffer) in zip(files, readBuffers) {
            var blocks = BlockLevels(rate: format.sampleRate, maxSeconds: Double(file.length) / format.sampleRate)
            var interleaved = [Float]()
            while file.framePosition < file.length {
                if watchdog?.didStall == true { throw stallError }
                let first = file.framePosition
                let got = try file.readFrames(into: buffer, count: 4096, scratch: scratch)
                guard got > 0 else { break }
                interleave(buffer, into: &interleaved)
                interleaved.withUnsafeBufferPointer { blocks.add($0, frames: Int(got), channels: Int(format.channelCount), at: first) }
                watchdog?.noteProgress()
            }
            levels.append(blocks.finish())
        }
        // How far apart the two files hold the same sound; the tap's goes into the merged file that much earlier
        let alignment = try SystemAudioAlignment.measure(tap: levels[0], backup: levels[1], duration: Double(max(files[0].length, files[1].length)) / format.sampleRate,
                                                         rate: format.sampleRate) { source, first, count in
            if watchdog?.didStall == true { throw stallError }
            watchdog?.noteProgress()
            return try samples(of: files[source == .tap ? 0 : 1], into: readBuffers[source == .tap ? 0 : 1], scratch: scratch, from: first, count: count)
        }
        let shift = AVAudioFramePosition(((alignment.offset ?? 0) * format.sampleRate).rounded())
        var frames = max(0, max(files[0].length - shift, files[1].length))
        // The call tap's audio, when its file has any: how far it is from the tap's
        var callLevels = [Float]()
        var callAlignment: SystemAudioAlignment.Measurement?
        if files.count > 2, levels[2].contains(where: { $0 > SystemAudioChoice.signal }) {
            callLevels = levels[2]
            callAlignment = try SystemAudioAlignment.measure(tap: levels[2], backup: levels[0], duration: Double(max(files[0].length, files[2].length)) / format.sampleRate,
                                                             rate: format.sampleRate, within: SystemAudioAlignment.extent(of: levels[2])) { source, first, count in
                if watchdog?.didStall == true { throw stallError }
                watchdog?.noteProgress()
                return try samples(of: files[source == .tap ? 2 : 0], into: readBuffers[source == .tap ? 2 : 0], scratch: scratch, from: first, count: count)
            }
        }
        let callShift = shift + AVAudioFramePosition(((callAlignment?.offset ?? 0) * format.sampleRate).rounded())
        let segments = SystemAudioChoice.plan(tap: levels[0], backup: levels[1], spans: spans, duration: Double(frames) / format.sampleRate, offset: Double(shift) / format.sampleRate,
                                              call: callLevels, callOffset: callAlignment?.offset ?? 0)
        let callStretches = SystemAudioChoice.callStretches(segments, call: callLevels, shift: Double(callShift) / format.sampleRate)
        if !callStretches.isEmpty, files.count > 2 {
            frames = max(frames, files[2].length - callShift)
        }
        let curve = SystemAudioChoice.tapGain(for: segments)
        RecLog.write("System audio alignment: " + alignment.text)
        RecLog.write("System audio of the sound-only recording: " + SystemAudioChoice.summary(segments) + (spans == nil ? " (the tap's spans were not known: it counts as alive throughout)" : ""))
        if let callAlignment {
            RecLog.write("Call audio alignment: " + SystemAudioAlignment.callText(callAlignment))
            RecLog.write("Call audio of the sound-only recording: " + SystemAudioChoice.callSummary(callStretches))
        }
        // Only the files the merge takes from: the call tap's when it has a stretch
        let merged = Array(files.prefix(callStretches.isEmpty ? 2 : 3))
        let shifts = [shift, 0, callShift]
        // The merge
        let outputFile = try AVAudioFile(forWriting: output, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        var outputClosed = false
        defer { if !outputClosed { outputFile.close() } }
        let mixed = try require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
        var gains = [Float]()
        var cursor = 0
        var position: AVAudioFramePosition = 0
        while position < frames {
            if watchdog?.didStall == true { throw stallError }
            let count = AVAudioFrameCount(min(4096, frames - position))
            // Where each file's frames begin in this piece, and how many it has for it
            var leads = [Int](), counts = [Int]()
            for (index, (file, buffer)) in zip(merged, readBuffers).enumerated() {
                let from = position + shifts[index]
                let first = max(0, from), end = min(file.length, from + AVAudioFramePosition(count))
                let readCount: Int
                if end > first {
                    if file.framePosition != first { file.framePosition = first }
                    readCount = Int(try file.readFrames(into: buffer, count: AVAudioFrameCount(end - first), scratch: scratch))
                } else {
                    buffer.frameLength = 0
                    readCount = 0
                }
                leads.append(Int(first - from))
                counts.append(readCount)
            }
            curve.values(from: position, count: Int(count), rate: format.sampleRate, cursor: &cursor, into: &gains)
            mixed.frameLength = count
            guard let out = mixed.floatChannelData, let tapData = readBuffers[0].floatChannelData, let backupData = readBuffers[1].floatChannelData else {
                throw RecordingError("The system audio could not be merged.")
            }
            let callData = merged.count > 2 ? readBuffers[2].floatChannelData : nil
            for channel in 0..<Int(format.channelCount) {
                for frame in 0..<Int(count) {
                    let tapFrame = frame - leads[0], backupFrame = frame - leads[1]
                    let fromTap = tapFrame >= 0 && tapFrame < counts[0] ? tapData[channel][tapFrame] : 0
                    let fromBackup = backupFrame >= 0 && backupFrame < counts[1] ? backupData[channel][backupFrame] : 0
                    out[channel][frame] = gains[frame] * fromTap + (1 - gains[frame]) * fromBackup
                }
                // The call tap's audio wherever the backup is taken
                if let callData {
                    for frame in 0..<Int(count) {
                        let callFrame = frame - leads[2]
                        if callFrame >= 0 && callFrame < counts[2] { out[channel][frame] += (1 - gains[frame]) * callData[channel][callFrame] }
                    }
                }
            }
            try outputFile.write(from: mixed)
            position += AVAudioFramePosition(count)
            watchdog?.noteProgress()
        }
        outputClosed = true
        outputFile.close()
        let longestIndex = merged.enumerated().max { $0.element.length < $1.element.length }?.offset ?? 0
        try verifyConversion(source: sourceURLs[longestIndex], output: output)
        return segments
    }

    /// `count` frames of an audio file from frame `first` on (which may be before its start), its channels added up to
    /// one; silence where the file has nothing. `buffer` is what it reads through.
    private static func samples(of file: AVAudioFile, into buffer: AVAudioPCMBuffer, scratch: AVAudioPCMBuffer? = nil, from first: Int64, count: Int) throws -> [Float] {
        var mono = [Float](repeating: 0, count: max(0, count))
        var position = max(0, first)
        let end = min(file.length, first + Int64(count))
        while position < end {
            if file.framePosition != position { file.framePosition = position }
            let remaining = AVAudioFrameCount(min(Int64(buffer.frameCapacity), end - position))
            let frames = Int(try file.readFrames(into: buffer, count: remaining, scratch: scratch))
            guard frames > 0, let data = buffer.floatChannelData else { break }
            for channel in 0..<Int(buffer.format.channelCount) {
                for frame in 0..<frames { mono[Int(position - first) + frame] += data[channel][frame] }
            }
            position += Int64(frames)
        }
        return mono
    }

    /// The frames of a non-interleaved buffer, one after the other with their channels side by side
    private static func interleave(_ buffer: AVAudioPCMBuffer, into samples: inout [Float]) {
        let channels = Int(buffer.format.channelCount), frames = Int(buffer.frameLength)
        if samples.count < channels * frames { samples = [Float](repeating: 0, count: channels * frames) }
        guard let data = buffer.floatChannelData else { return }
        for frame in 0..<frames {
            for channel in 0..<channels { samples[frame * channels + channel] = data[channel][frame] }
        }
    }

    private static func require<T>(_ value: T?) throws -> T {
        guard let value else { throw RecordingError("The audio could not be mixed.") }
        return value
    }

    /// How far into the files `checkTiming` looks, and in what steps
    private static let timingSeconds = 30.0
    private static let timingStep = 0.01

    /// Throws when the mix `output` is out of step with the files it was mixed from (`sources`, each with the volume
    /// it was mixed at). A mix that starts late or early into its files still has their length, so only its sound
    /// tells: the loudness of its first 30 s, in 10 ms steps, must match what the sources add up to without an
    /// offset better than none. Sources without changes in loudness there pass, as there is nothing to tell from.
    static func checkTiming(of output: URL, sources: [(url: URL, volume: Float)], limited: Bool = false) throws {
        let mixed = try envelope(of: output)
        let parts = try sources.map { source in try envelope(of: source.url).map { $0 * Double(source.volume) } }
        let count = max(mixed.count, parts.map(\.count).max() ?? 0)
        let maximumOffset = min(Int(2 / timingStep), count / 4)
        guard maximumOffset > 2 else { return }
        // Loudness adds up as power: the sources are not expected to cancel each other out
        let expected = (0..<count).map { step -> Double in
            let sum = parts.reduce(0.0) { acc, part in step < part.count ? acc + part[step] * part[step] : acc }.squareRoot()
            return limited ? min(sum, PeakLimiter.ceiling) : sum
        }
        let minimumOverlap = max(1, count / 2)
        /// Mean difference between the mix, moved by `offset` steps, and what is expected
        func difference(at offset: Int) -> Double {
            let first = max(0, -offset)
            let end = min(expected.count, mixed.count - offset)
            let overlap = end - first
            guard overlap >= minimumOverlap else { return .infinity }
            var diff = 0.0
            var energy = 0.0
            for index in first..<end {
                let m = mixed[index + offset], e = expected[index]
                diff += abs(m - e)
                energy += m * m + e * e
            }
            // An overlap of silence proves nothing about alignment
            guard (energy / Double(overlap * 2)).squareRoot() > silence else { return .infinity }
            return diff / Double(overlap)
        }
        let zeroDifference = difference(at: 0)
        guard zeroDifference.isFinite else { return }
        let differences = (-maximumOffset...maximumOffset).map { (offset: $0, difference: difference(at: $0)) }
        guard let best = differences.min(by: { $0.difference < $1.difference }) else { return }
        // Up to 20 ms is the encoder's doing; a match elsewhere that is better by half is no chance
        if abs(best.offset) > 2 && best.difference < zeroDifference / 2 {
            throw RecordingError(String(format: "The mixed audio is out of step with the recording by %.2f s.", Double(abs(best.offset)) * timingStep))
        }
    }

    /// The loudness (RMS of all channels) of the first `timingSeconds` of an audio file, one value per `timingStep`
    private static func envelope(of url: URL) throws -> [Double] {
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        let step = AVAudioFrameCount(max(1, (rate * timingStep).rounded()))
        let frames = min(file.length, AVAudioFramePosition(rate * timingSeconds))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: step),
              let scratch = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: step) else {
            throw RecordingError("The audio cannot be read to check the mix.")
        }
        var levels = [Double]()
        while file.framePosition < frames {
            let want = min(step, AVAudioFrameCount(frames - file.framePosition))
            let got = try file.readFrames(into: buffer, count: want, scratch: scratch)
            guard got > 0, let data = buffer.floatChannelData else { break }
            let channels = Int(buffer.format.channelCount)
            let length = Int(got)
            var sum = 0.0
            for channel in 0..<channels {
                for frame in 0..<length { sum += Double(data[channel][frame]) * Double(data[channel][frame]) }
            }
            levels.append((sum / Double(channels * length)).squareRoot())
        }
        return levels
    }

    // MARK: - Verification

    /// How much longer or shorter than its video the audio of a mixed recording may be
    static let maxAudioVideoDifference: Double = 2
    /// How much shorter than its video the audio of a recording that was never closed may be: its tracks end
    /// where the last fragment of each reached the disk, and audio lags the picture by up to a fragment
    static var unfinishedAudioShortfall: Double { CMTimeGetSeconds(MovieWriter.fragmentInterval) + maxAudioVideoDifference }

    /// Throws unless `output` is a complete mix of `source`: one video and one audio track (two with the
    /// microphone kept separate, `plan`), whose lengths differ by `maxAudioVideoDifference` at most (the audio of an
    /// `unfinished` recording, one never closed, may be up to `unfinishedAudioShortfall` shorter), as long as the
    /// source to within a second, with the microphone audible where only the microphone had sound, and the system
    /// audio at the level of the source the plan took for it where only it had sound: neither missing nor doubled.
    /// With "Level Voices" (`plan.leveling`) those levels are the tracks' times the gains the mix gave them.
    /// `plan` is what the mix returned; without it the system audio's sources are chosen again.
    static func verify(source: URL, output: URL, unfinished: Bool = false, plan: MixPlan? = nil,
                       onAbandonedExit: (@Sendable () -> Void)? = nil) async throws {
        guard FileManager.default.fileExists(atPath: output.path) else { throw RecordingError("The mixed recording was not written.") }
        let raw = AVURLAsset(url: source)
        let mixed = AVURLAsset(url: output)
        let video = try await mixed.loadTracks(withMediaType: .video)
        let audio = try await mixed.loadTracks(withMediaType: .audio).sorted { $0.trackID < $1.trackID }
        let separate = plan?.separateMicrophone ?? false
        guard video.count == 1, let mixedAudio = audio.first, audio.count == (separate ? 2 : 1) else {
            throw RecordingError(separate ? "The mixed recording does not have one video and two audio tracks." : "The mixed recording does not have one video and one audio track.")
        }
        let rawSeconds = CMTimeGetSeconds(try await raw.load(.duration))
        let mixedSeconds = CMTimeGetSeconds(try await mixed.load(.duration))
        let videoSeconds = CMTimeGetSeconds(try await video[0].load(.timeRange).duration)
        let audioSeconds = CMTimeGetSeconds(try await mixedAudio.load(.timeRange).duration)
        // A microphone padded with silence far beyond the picture once passed every check below: a 20-minute call
        // came out with 38 minutes of audio
        let shortfall = unfinished ? unfinishedAudioShortfall : maxAudioVideoDifference
        guard videoSeconds.isFinite, audioSeconds.isFinite, audioSeconds - videoSeconds <= maxAudioVideoDifference,
              videoSeconds - audioSeconds <= shortfall else {
            throw RecordingError(String(format: "The audio of the mixed recording is %.1f s long and its video %.1f s.", audioSeconds, videoSeconds))
        }
        guard rawSeconds.isFinite, mixedSeconds.isFinite, abs(rawSeconds - mixedSeconds) <= 1 else {
            throw RecordingError(String(format: "The mixed recording is %.1f s long, the recording %.1f s.", mixedSeconds, rawSeconds))
        }
        let rawVideoSeconds = CMTimeGetSeconds(try await raw.loadTracks(withMediaType: .video).first?.load(.timeRange).duration ?? .zero)
        guard videoSeconds.isFinite, rawVideoSeconds.isFinite, videoSeconds >= rawVideoSeconds - 1 else {
            throw RecordingError("The video of the mixed recording is shorter than the recording.")
        }
        let layout = try await Layout.read(try await raw.loadTracks(withMediaType: .audio))
        var used = plan ?? MixPlan(segments: [], separateMicrophone: false)
        if plan == nil, let system = layout.system, let backup = layout.backup {
            let chosen = try await choose(tap: system, backup: backup, call: layout.call, in: raw, spans: nil, align: false)
            used.segments = chosen.segments
            used.callStretches = chosen.callStretches
        }
        // Compare `mixedAudio` only against the tracks that were actually mixed into it, accounting for alignment shifts
        let tapOffset = used.alignment?.offset ?? 0
        let callOffset = tapOffset + (used.callAlignment?.offset ?? 0)
        var expectedMixedSeconds = 0.0
        let mixedSources: [(track: AVAssetTrack, shift: Double)] = [
            layout.system.map { ($0, tapOffset) },
            layout.backup.map { ($0, 0) },
            (!used.callStretches.isEmpty ? layout.call : nil).map { ($0, callOffset) },
            (!separate ? layout.microphone : nil).map { ($0, 0) },
        ].compactMap { $0 }
        for (track, shift) in mixedSources {
            let trackEnd = CMTimeGetSeconds(try await track.load(.timeRange).end)
            if trackEnd.isFinite { expectedMixedSeconds = max(expectedMixedSeconds, trackEnd - shift) }
        }
        guard audioSeconds.isFinite, audioSeconds >= expectedMixedSeconds - 1 else {
            throw RecordingError("The audio of the mixed recording is shorter than the recording.")
        }
        if separate, let rawMic = layout.microphone {
            let rawMicSeconds = CMTimeGetSeconds(try await rawMic.load(.timeRange).duration)
            let mixedMicSeconds = CMTimeGetSeconds(try await audio[1].load(.timeRange).duration)
            guard rawMicSeconds.isFinite, mixedMicSeconds.isFinite, mixedMicSeconds >= rawMicSeconds - 1,
                  mixedMicSeconds - videoSeconds <= maxAudioVideoDifference,
                  videoSeconds - mixedMicSeconds <= shortfall else {
                throw RecordingError(String(format: "The microphone track of the mixed recording is %.1f s long, the recording %.1f s.", mixedMicSeconds, rawMicSeconds))
            }
        }
        guard layout.system != nil else { return }
        let checkBox = SendableBox((layout: layout, raw: raw, mixedAudio: mixedAudio, mixed: mixed, plan: used))
        try await runWithWatchdog(onAbandonedExit: onAbandonedExit) { watchdog in
            let v = checkBox.value
            try checkLevels(v.layout, in: v.raw, mixed: v.mixedAudio, in: v.mixed, plan: v.plan, seconds: rawSeconds, watchdog: watchdog)
        }
    }

    /// Throws unless `output`, an audio file converted from the audio file `source`, opens and is as long as
    /// `source` to within a second. The MP3 encoder does not report a failed write, so an empty or cut-off file
    /// is only found here.
    static func verifyConversion(source: URL, output: URL) throws {
        func seconds(_ url: URL) -> Double? {
            guard let file = try? AVAudioFile(forReading: url), file.fileFormat.sampleRate > 0 else { return nil }
            return Double(file.length) / file.fileFormat.sampleRate
        }
        guard let outputSeconds = seconds(output), outputSeconds > 0 else { throw RecordingError("The converted file was not written completely.") }
        guard let sourceSeconds = seconds(source) else { throw RecordingError("The recording cannot be read to check the converted file.") }
        guard abs(outputSeconds - sourceSeconds) <= 1 else {
            throw RecordingError(String(format: "The converted file is %.1f s long, the recording %.1f s.", outputSeconds, sourceSeconds))
        }
    }

    #if canImport(LAME)
    /// Encodes `source` to MP3 at `bitrate` kbit/s into `destination` via LAME directly. Uses the shared
    /// `AVAudioFile.readFrames` helper for EOF/short-read safety, always flushes LAME's tail, validates every LAME
    /// return code and every POSIX `write`, and updates `watchdog` on every chunk.
    static func encodeToMP3(source: URL, destination: URL, bitrate: Int, watchdog: StallWatchdog? = nil) throws {
        let sourceFile = try AVAudioFile(forReading: source)
        guard sourceFile.length > 0 else {
            throw RecordingError("The recording has no audio to convert.")
        }
        let format = sourceFile.processingFormat
        let channels = Int(format.channelCount)
        guard channels == 1 || channels == 2, format.sampleRate > 0,
              format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else {
            throw RecordingError("Unsupported audio format for MP3 conversion.")
        }
        guard let lame = lame_init() else {
            throw RecordingError("Could not initialize the MP3 encoder.")
        }
        defer { lame_close(lame) }

        lame_set_in_samplerate(lame, Int32(format.sampleRate.rounded()))
        lame_set_out_samplerate(lame, 48000)
        lame_set_quality(lame, 2)
        lame_set_num_channels(lame, Int32(channels))
        lame_set_brate(lame, Int32(bitrate))
        guard lame_init_params(lame) >= 0 else {
            throw RecordingError("Could not configure the MP3 encoder.")
        }

        let frameCount: AVAudioFrameCount = 8192
        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let scratchBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw RecordingError("Could not allocate an audio buffer for MP3 conversion.")
        }
        // LAME worst-case output size: 1.25 * out_samples + 7200 (accounting for upsampling to 48 kHz)
        let outFrames = ceil(Double(frameCount) * max(1.0, 48000.0 / format.sampleRate))
        let mp3Capacity = Int(outFrames * 1.25) + 7200
        var mp3Buffer = [UInt8](repeating: 0, count: mp3Capacity)

        let fd = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var closed = false
        defer { if !closed { _ = Darwin.close(fd) } }

        func writeAll(_ bytes: UnsafePointer<UInt8>, count: Int) throws {
            var written = 0
            while written < count {
                let result = Darwin.write(fd, bytes.advanced(by: written), count - written)
                if result < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                if result == 0 {
                    throw RecordingError("The MP3 file could not be written completely.")
                }
                written += result
            }
        }

        while sourceFile.framePosition < sourceFile.length {
            if watchdog?.didStall == true {
                throw RecordingError(String(format: "Converting to MP3 made no progress for %d seconds and was given up.", Int(stallLimit)))
            }
            let readFrames = try sourceFile.readFrames(into: pcmBuffer, count: frameCount, scratch: scratchBuffer)
            if readFrames == 0 { break }

            guard let floatData = pcmBuffer.floatChannelData else {
                throw RecordingError("Unsupported PCM buffer format for MP3 conversion.")
            }
            let left = floatData[0]
            let right = channels >= 2 ? floatData[1] : floatData[0]
            let encoded: Int32 = try mp3Buffer.withUnsafeMutableBufferPointer { out in
                guard let outBase = out.baseAddress else {
                    throw RecordingError("Could not access the MP3 output buffer.")
                }
                return lame_encode_buffer_ieee_float(lame, left, right, Int32(readFrames), outBase, Int32(out.count))
            }
            guard encoded >= 0 else {
                throw RecordingError("The MP3 encoder failed (error \(encoded)).")
            }
            if encoded > 0 {
                try mp3Buffer.withUnsafeBufferPointer { out in
                    guard let base = out.baseAddress else { throw RecordingError("Could not access the MP3 output buffer.") }
                    try writeAll(base, count: Int(encoded))
                }
            }
            watchdog?.noteProgress()
        }

        let flushed: Int32 = try mp3Buffer.withUnsafeMutableBufferPointer { out in
            guard let outBase = out.baseAddress else {
                throw RecordingError("Could not access the MP3 output buffer.")
            }
            return lame_encode_flush(lame, outBase, Int32(out.count))
        }
        guard flushed >= 0 else {
            throw RecordingError("The MP3 encoder failed while flushing (error \(flushed)).")
        }
        if flushed > 0 {
            try mp3Buffer.withUnsafeBufferPointer { out in
                guard let base = out.baseAddress else { throw RecordingError("Could not access the MP3 output buffer.") }
                try writeAll(base, count: Int(flushed))
            }
        }

        closed = true
        if Darwin.close(fd) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }
    #endif

    /// A sound below this (-60 dBFS) counts as silence
    private static let silence = 0.001
    /// How far the system audio in the mix may be from the level of its source where only it has sound: half of it
    /// is missing it, one and a half times it is the same sound twice (two sources of one sound add up to twice the
    /// level)
    private static let systemLevelRange = 0.5...1.5

    /// Looks at up to 30 one-second windows spread over the recording. Where the microphone has sound and system
    /// audio has next to none, the mix must have sound of about the microphone's level. Where the system audio has
    /// sound from one source (the tap's or the backup's, as the plan took it; the backup's together with the call
    /// tap's when the plan added that) and the microphone next to none, the mix must have it at its level: not
    /// missing, as a dead tap would leave it, and not twice. Throws when either
    /// fails in half of its windows or more. A recording without such windows passes: there is nothing to tell from.
    /// A mix made with "Level Voices" is held to the same, with each side at the level its gain gives it; where
    /// the peaks of a window, at those gains, are over the limiter's ceiling, the mix may be lower by as much as
    /// the limiter can have taken off there and no more.
    private static func checkLevels(_ layout: Layout, in raw: AVAsset, mixed: AVAssetTrack, in mixedAsset: AVAsset, plan: MixPlan, seconds: Double, watchdog: StallWatchdog? = nil) throws {
        guard let system = layout.system else { return }
        let count = min(30, Int(seconds))
        guard count > 0 else { return }
        // The microphone counts against the mix's track only when it is mixed into it
        let microphone = plan.separateMicrophone ? nil : layout.microphone
        var microphoneOnly = 0, microphoneMissing = 0
        var systemOnly = 0, systemWrong = 0
        // The gains "Level Voices" gave the two sides, 1 without it
        let systemFactor = Double(plan.leveling?.system.factor ?? 1), microphoneFactor = Double(plan.leveling?.microphone?.factor ?? 1)
        let tapOffset = plan.alignment?.offset ?? 0
        let callOffset = tapOffset + (plan.callAlignment?.offset ?? 0)
        // Include a 0.2 s pre-roll for peak measurement when Level Voices is on so limiter release tails are accounted for
        let preRoll = plan.leveling != nil ? 0.2 : 0.0
        func windowRange(start: Double, offset: Double = 0, preRoll: Double = 0) -> (range: CMTimeRange, rmsStart: Double?) {
            let windowStart = max(0, start + offset)
            let from = max(0, windowStart - preRoll)
            let to = max(from, start + 1 + offset)
            let range = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 48000), duration: CMTime(seconds: to - from, preferredTimescale: 48000))
            return (range, preRoll > 0 ? windowStart : nil)
        }
        for index in 0..<count {
            if watchdog?.didStall == true {
                throw RecordingError(String(format: "Verifying the mix made no progress for %d seconds and was given up.", Int(stallLimit)))
            }
            let middle = (Double(index) + 0.5) * seconds / Double(count)
            let start = max(0, middle - 0.5)
            let baseWindow = windowRange(start: start, preRoll: preRoll)
            let mixWindow = windowRange(start: start)
            let sources = plan.sources(from: start, to: start + 1)
            var systemLevel = Level()
            if sources.contains(.tap) {
                let tapWindow = windowRange(start: start, offset: tapOffset, preRoll: preRoll)
                systemLevel = try level(of: system, in: raw, range: tapWindow.range, rmsStart: tapWindow.rmsStart, watchdog: watchdog)
            }
            if sources.contains(.backup), let backup = layout.backup {
                var backupLevel = try level(of: backup, in: raw, range: baseWindow.range, rmsStart: baseWindow.rmsStart, watchdog: watchdog)
                // With the call tap's audio added there: two different sounds, whose powers add up
                if let call = layout.call, plan.callStretches.contains(where: { $0.end > start && $0.start < start + 1 }) {
                    let callWindow = windowRange(start: start, offset: callOffset, preRoll: preRoll)
                    let added = try level(of: call, in: raw, range: callWindow.range, rmsStart: callWindow.rmsStart, watchdog: watchdog)
                    backupLevel = Level(rms: (backupLevel.rms * backupLevel.rms + added.rms * added.rms).squareRoot(), peak: backupLevel.peak + added.peak)
                }
                systemLevel = Level(rms: max(systemLevel.rms, backupLevel.rms), peak: max(systemLevel.peak, backupLevel.peak))
            }
            let microphoneLevel = try microphone.map { try level(of: $0, in: raw, range: baseWindow.range, rmsStart: baseWindow.rmsStart, watchdog: watchdog) } ?? Level()
            let mixedLevel = try level(of: mixed, in: mixedAsset, range: mixWindow.range, watchdog: watchdog).rms
            watchdog?.noteProgress()
            // What each side is in the mix
            let systemInMix = systemLevel.rms * systemFactor, microphoneInMix = microphoneLevel.rms * microphoneFactor
            // The least of it the limiter can have left
            var kept = 1.0
            if plan.leveling != nil {
                let peak = systemLevel.peak * systemFactor + microphoneLevel.peak * microphoneFactor
                if peak > PeakLimiter.ceiling { kept = PeakLimiter.ceiling / peak }
            }
            if microphoneLevel.rms > silence && systemInMix < microphoneInMix / 4 {
                microphoneOnly += 1
                if mixedLevel < microphoneInMix / 4 * kept { microphoneMissing += 1 }
            }
            if sources.count == 1 && systemLevel.rms > silence && microphoneInMix < systemInMix / 4 {
                systemOnly += 1
                if !((systemLevelRange.lowerBound * kept)...systemLevelRange.upperBound).contains(mixedLevel / systemInMix) { systemWrong += 1 }
            }
        }
        print("Mix check: \(count) windows, \(microphoneOnly) with the microphone alone, \(microphoneMissing) of them without it in the mix; \(systemOnly) with system audio alone, \(systemWrong) of them not at its level in the mix")
        if microphoneOnly > 0 && microphoneMissing * 2 >= microphoneOnly {
            throw RecordingError("The microphone is in the recording but cannot be heard in the mixed audio.")
        }
        if systemOnly > 0 && systemWrong * 2 >= systemOnly {
            throw RecordingError("The system audio is in the recording but the mixed audio does not have it at its level.")
        }
    }

    /// How loud a stretch of a track is, 1 being full scale: the RMS of all its channels, and its largest sample
    private struct Level {
        var rms = 0.0
        var peak = 0.0
    }

    /// The level of all channels of `track` within `range` (stereo-upmixed at 48 kHz to match `mix()`).
    /// When `rmsStart` is set, RMS is accumulated only from `rmsStart` onward while `peak` covers all of `range`.
    private static func level(of track: AVAssetTrack, in asset: AVAsset, range: CMTimeRange, rmsStart: Double? = nil, watchdog: StallWatchdog? = nil) throws -> Level {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: trackSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw RecordingError("The audio cannot be read to check the mix.") }
        reader.add(output)
        reader.timeRange = range
        guard reader.startReading() else { throw reader.error ?? RecordingError("The audio cannot be read to check the mix.") }
        let readerBox = SendableBox(reader)
        watchdog?.setCancelAction { readerBox.value.cancelReading() }
        defer { watchdog?.setCancelAction(nil) }
        var sum = 0.0
        var count = 0
        var peak: Float = 0
        var samples = [Float]()
        let rmsStartFrame = rmsStart.flatMap { frameIndex(seconds: $0) }
        while let buffer = output.copyNextSampleBuffer() {
            if watchdog?.didStall == true {
                reader.cancelReading()
                throw RecordingError(String(format: "Verifying the mix made no progress for %d seconds and was given up.", Int(stallLimit)))
            }
            guard let frames = TrackPCM.copy(buffer, into: &samples) else { continue }
            let length = frames * 2
            let firstFrame = frameIndex(seconds: CMTimeGetSeconds(buffer.presentationTimeStamp))
            let rmsSkipFrames: Int
            if let rmsStartFrame, let firstFrame {
                rmsSkipFrames = firstFrame < rmsStartFrame ? Int(min(Int64(frames), rmsStartFrame - firstFrame)) : 0
            } else {
                rmsSkipFrames = 0
            }
            for i in 0..<length {
                let raw = samples[i]
                guard raw.isFinite else { continue }
                peak = max(peak, abs(raw))
                if i >= rmsSkipFrames * 2 {
                    sum += Double(raw) * Double(raw)
                    count += 1
                }
            }
        }
        guard reader.status == .completed else { throw reader.error ?? RecordingError("The audio cannot be read to check the mix.") }
        return Level(rms: count > 0 ? (sum / Double(count)).squareRoot() : 0, peak: Double(peak))
    }

    // MARK: - Leftovers of an earlier run

    /// What can be told about a leftover recording by opening it
    struct Inspection {
        /// Nil when the file does not open
        let seconds: Double?
        /// Whether the file is still laid out for fragments, as it is recorded: its header announces them
        /// (`canContainFragments`), also before the first fragment after the header was written. Closing it rewrites
        /// it as an ordinary movie. (`containsFragments` is false for a file cut off within its first fragment.)
        let fragmented: Bool
        /// One video track and two to four audio tracks
        let mixable: Bool
        /// How many audio tracks it has
        var audioTracks = 0
        /// Whether one of them is the call tap's, and whether one is the microphone's (`Layout`: by the tracks'
        /// titles, by their number in a file without titles)
        var hasCallAudio = false
        var hasMicrophone = false
    }

    static func inspect(_ url: URL) async -> Inspection {
        let asset = AVURLAsset(url: url)
        guard let (playable, duration) = try? await asset.load(.isPlayable, .duration), playable else {
            return Inspection(seconds: nil, fragmented: true, mixable: false)
        }
        let length = CMTimeGetSeconds(duration)
        guard length.isFinite, length > 0 else { return Inspection(seconds: nil, fragmented: true, mixable: false) }
        // When in doubt the file counts as not closed
        let fragmented = (try? await asset.load(.canContainFragments)) ?? true
        let video = (try? await asset.loadTracks(withMediaType: .video).count) ?? 0
        let tracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        let audio = tracks.count
        let layout = (try? await Layout.read(tracks)) ?? Layout()
        return Inspection(seconds: length, fragmented: fragmented, mixable: video == 1 && (2...4).contains(audio), audioTracks: audio,
                          hasCallAudio: layout.call != nil, hasMicrophone: layout.microphone != nil)
    }
}

/// One audio track read as 48 kHz stereo float, interleaved, by the frame: `add` puts the frames of a range into a
/// mix, each by its gain, placing every buffer the reader hands over at its own time (the tap's track `earlier`
/// frames before it, where the backup has the same sound). Sparse gaps between buffers are emitted as virtual silence
/// without allocating zeros, and tiny ±2-sample PTS rounding jitter from resampling is stitched contiguously. Used on
/// one queue at a time.
final class TrackPCM {
    /// A contiguous run of decoded interleaved stereo frames starting at timeline frame `start`
    private struct Segment {
        var start: Int64
        var samples: [Float]
        var head: Int = 0
        var available: Int { (samples.count - head) / 2 }
        var end: Int64 { start + Int64(available) }
    }

    /// Maximum PTS rounding jitter (in samples) treated as contiguous audio (avoids 1-sample clicks when resampling)
    private static let contiguousJitter: Int64 = 2

    private let nextBuffer: () -> CMSampleBuffer?
    private var segments = [Segment]()
    private var ended = false
    private var incoming = [Float]()
    /// How many frames earlier than its buffers say the track goes into the mix
    private let earlier: Int64

    convenience init(_ output: AVAssetReaderTrackOutput, earlier: Int64 = 0) {
        self.init(earlier: earlier) { output.copyNextSampleBuffer() }
    }

    init(earlier: Int64 = 0, next: @escaping () -> CMSampleBuffer?) {
        self.earlier = earlier
        self.nextBuffer = next
    }

    /// Copies the samples of an interleaved stereo float buffer into `samples` (made large enough); returns how many
    /// frames it has, nil when it has none
    static func copy(_ buffer: CMSampleBuffer, into samples: inout [Float]) -> Int? {
        guard let block = buffer.dataBuffer else { return nil }
        let count = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
        guard count >= 2 else { return nil }
        if samples.count < count { samples = [Float](repeating: 0, count: count) }
        let status = samples.withUnsafeMutableBytes { bytes -> OSStatus in
            guard let base = bytes.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size, destination: base)
        }
        return status == kCMBlockBufferNoErr ? count / 2 : nil
    }

    /// Reads what is left of the track, which the mix does not need
    func drain() {
        while !ended {
            if nextBuffer() == nil { ended = true }
        }
        segments = []
    }

    /// Adds the frames `from` to `from + count` of the track, each times `gains[i]` (1 without gains), into `mix`
    /// (interleaved stereo, `count` frames). Frames before `from` are let go: the mix only goes forward.
    func add(into mix: inout [Float], from: Int64, count: Int, gains: [Float]?) {
        let needed = from + Int64(count)
        while !ended && (segments.last?.end ?? Int64.min) < needed {
            guard let buffer = nextBuffer() else {
                ended = true
                break
            }
            guard let frames = TrackPCM.copy(buffer, into: &incoming) else { continue }
            guard let ptsFrame = RecordingMixer.frameIndex(seconds: CMTimeGetSeconds(buffer.presentationTimeStamp)) else { continue }
            let first = ptsFrame - earlier
            if let lastIndex = segments.indices.last {
                let expected = segments[lastIndex].end
                let delta = first - expected
                if abs(delta) <= TrackPCM.contiguousJitter {
                    // Resampling jitter (±1–2 samples): append contiguously without inserting a zero click or dropping samples
                    segments[lastIndex].samples.append(contentsOf: incoming[0..<(frames * 2)])
                } else if delta > TrackPCM.contiguousJitter {
                    // Sparse gap: keep a new segment starting at `first` without materializing zeros
                    if first + Int64(frames) > from {
                        let skip = first < from ? Int(min(Int64(frames), from - first)) : 0
                        if skip < frames {
                            segments.append(Segment(start: first + Int64(skip), samples: Array(incoming[(skip * 2)..<(frames * 2)])))
                        }
                    }
                } else {
                    // Overlap past jitter threshold: skip already-covered frames
                    let skip = Int(min(Int64(frames), expected - first))
                    if skip < frames {
                        segments[lastIndex].samples.append(contentsOf: incoming[(skip * 2)..<(frames * 2)])
                    }
                }
            } else {
                guard first + Int64(frames) > from else { continue }
                let skip = first < from ? Int(min(Int64(frames), from - first)) : 0
                if skip < frames {
                    segments.append(Segment(start: first + Int64(skip), samples: Array(incoming[(skip * 2)..<(frames * 2)])))
                }
            }
        }
        while !segments.isEmpty {
            if segments[0].end <= from {
                segments.removeFirst()
            } else if from > segments[0].start {
                let drop = Int(from - segments[0].start)
                segments[0].head += drop * 2
                segments[0].start = from
                if segments[0].head > 65536 {
                    segments[0].samples.removeFirst(segments[0].head)
                    segments[0].head = 0
                }
                break
            } else {
                break
            }
        }
        for segment in segments {
            guard segment.start < needed else { break }
            let segStart = max(from, segment.start)
            let segEnd = min(needed, segment.end)
            let segFrames = Int(segEnd - segStart)
            guard segFrames > 0 else { continue }
            let mixOffset = Int(segStart - from)
            let srcOffset = segment.head + Int(segStart - segment.start) * 2
            segment.samples.withUnsafeBufferPointer { source in
                for index in 0..<segFrames {
                    let gain = gains?[mixOffset + index] ?? 1
                    let at = (mixOffset + index) * 2
                    let src = srcOffset + index * 2
                    mix[at] += source[src] * gain
                    mix[at + 1] += source[src + 1] * gain
                }
            }
        }
    }
}

/// The mixed audio track, made `chunk` frames at a time from the parts: each track at its gain over time (the
/// backup at one minus the tap's) and its `scale`, added up, as sample buffers of 48 kHz stereo float. With a
/// limiter the sum goes through it, and comes out where it went in: the limiter's delay is left out at the start
/// and made up at the end.
final class MixedAudio {
    struct Part {
        let track: TrackPCM
        /// Nil: the whole track
        let gain: GainCurve?
        /// Whether the part takes one minus `gain`
        let complement: Bool
        /// The part's level for the whole recording ("Level Voices"), 1 as recorded
        var scale: Float = 1
    }

    static let chunk = 4096
    private let parts: [Part]
    private let frames: Int64
    private let format: AVAudioFormat
    private var position: Int64 = 0
    private var cursors: [Int]
    private var gains = [Float]()
    private var mix = [Float]()
    private var limiter: PeakLimiter?
    /// Frames the limiter has returned that are still to be left out (its delay) and whether its last ones were asked for
    private var leftOut = 0
    private var flushed = false
    /// Limited frames not handed on yet, interleaved, and how many frames were
    private var limited = [Float]()
    private var handedOn: Int64 = 0
    /// Set when a buffer could not be made: the mix is then incomplete
    private(set) var failed = false

    /// The most the limiter took off, in dB; 0 without one
    var limiterReduction: Double { limiter?.reduction ?? 0 }

    init?(parts: [Part], frames: Int64, limiter: PeakLimiter? = nil) {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: RecordingMixer.sampleRate, channels: 2, interleaved: true) else { return nil }
        self.parts = parts
        self.frames = frames
        self.format = format
        self.limiter = limiter
        leftOut = limiter?.delay ?? 0
        cursors = parts.map { _ in 0 }
    }

    /// Adds up the next piece of the parts into `mix`; returns how many frames it has, 0 at the end
    private func add() -> Int {
        guard position < frames else { return 0 }
        let count = Int(min(Int64(MixedAudio.chunk), frames - position))
        if mix.count < count * 2 { mix = [Float](repeating: 0, count: count * 2) }
        for index in 0..<(count * 2) { mix[index] = 0 }
        for (index, part) in parts.enumerated() {
            if let curve = part.gain {
                curve.values(from: position, count: count, rate: RecordingMixer.sampleRate, cursor: &cursors[index], into: &gains)
                if part.complement { for frame in 0..<count { gains[frame] = 1 - gains[frame] } }
                if part.scale != 1 { for frame in 0..<count { gains[frame] *= part.scale } }
                part.track.add(into: &mix, from: position, count: count, gains: gains)
            } else if part.scale != 1 {
                if gains.count < count { gains = [Float](repeating: 0, count: count) }
                for frame in 0..<count { gains[frame] = part.scale }
                part.track.add(into: &mix, from: position, count: count, gains: gains)
            } else {
                part.track.add(into: &mix, from: position, count: count, gains: nil)
            }
        }
        position += Int64(count)
        return count
    }

    /// Reads what is left of the tracks: the reader completes only once every output has been read to its end
    private func drain() { parts.forEach { $0.track.drain() } }

    /// Hands the next piece of the plain sum (interleaved stereo, and its frames) to `body`; false at the end, when
    /// there was none. For measuring: no limiter, no buffers.
    func sum(_ body: (UnsafeBufferPointer<Float>, Int) -> Void) -> Bool {
        let count = add()
        guard count > 0 else {
            drain()
            return false
        }
        mix.withUnsafeBufferPointer { body($0, count) }
        return true
    }

    /// The next piece of the mix, nil at its end
    func next() -> CMSampleBuffer? {
        guard !failed else {
            drain()
            return nil
        }
        var made: CMSampleBuffer?
        guard piece({ samples, count, at in made = buffer(of: samples, frames: count, at: at) }) else { return nil }
        return made
    }

    /// Hands the next piece of the mix to `body`: interleaved stereo, how many frames, and the frame of the mix it
    /// begins at. Through the limiter when there is one. False at the end, when there was none.
    func piece(_ body: (UnsafeBufferPointer<Float>, Int, Int64) -> Void) -> Bool {
        guard limiter != nil else {
            let at = position
            let count = add()
            guard count > 0 else {
                drain()
                return false
            }
            mix.withUnsafeBufferPointer { body($0, count, at) }
            return true
        }
        // Through the limiter until it has returned something past its delay, or everything
        while limited.isEmpty {
            var count = add()
            if count == 0 {
                guard !flushed else {
                    drain()
                    return false
                }
                // The frames still inside the limiter
                flushed = true
                count = limiter?.delay ?? 0
                guard count > 0 else { continue }
                if mix.count < count * 2 { mix = [Float](repeating: 0, count: count * 2) }
                for index in 0..<(count * 2) { mix[index] = 0 }
            }
            mix.withUnsafeMutableBufferPointer { limiter?.process($0, frames: count) }
            let skipped = min(leftOut, count)
            leftOut -= skipped
            if skipped < count { limited.append(contentsOf: mix[(skipped * 2)..<(count * 2)]) }
        }
        let count = limited.count / 2
        limited.withUnsafeBufferPointer { body($0, count, handedOn) }
        handedOn += Int64(count)
        limited.removeAll(keepingCapacity: true)
        return true
    }

    /// `frames` frames of interleaved stereo as a sample buffer at frame `at`; nil, and `failed`, when it cannot be made
    private func buffer(of samples: UnsafeBufferPointer<Float>, frames count: Int, at: Int64) -> CMSampleBuffer? {
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)), let data = pcm.floatChannelData,
              let base = samples.baseAddress else {
            failed = true
            return nil
        }
        pcm.frameLength = AVAudioFrameCount(count)
        data[0].update(from: base, count: count * 2)
        guard let buffer = AudioSilence.sampleBuffer(from: pcm, description: format.formatDescription, at: CMTime(value: at, timescale: CMTimeScale(RecordingMixer.sampleRate))) else {
            failed = true
            return nil
        }
        return buffer
    }
}

/// The RMS level of audio every `SystemAudioChoice.block` seconds, all channels together
struct BlockLevels {
    private let size: Int64
    private let maxBlocks: Int
    private var sums = [Double]()
    private var counts = [Int]()

    init(rate: Double, maxSeconds: Double? = nil) {
        size = max(1, Int64((rate * SystemAudioChoice.block).rounded()))
        let capSeconds = max(60, (maxSeconds.flatMap { $0.isFinite ? $0 : nil } ?? 24 * 3600) + 60)
        maxBlocks = min(8_640_000, Int((capSeconds / SystemAudioChoice.block).rounded(.up)))
    }

    /// `frames` frames of `channels` interleaved samples, the first at frame `first`
    mutating func add(_ samples: UnsafeBufferPointer<Float>, frames: Int, channels: Int, at first: Int64) {
        guard frames > 0, channels > 0 else { return }
        // Clip leading negative-PTS frames (e.g. AAC priming) instead of dropping the whole buffer
        let skip = first < 0 ? Int(min(Int64(frames), -first)) : 0
        guard skip < frames else { return }
        let startFrame = first + Int64(skip)
        let maxFrame = Int64(maxBlocks) * size
        guard startFrame < maxFrame else { return }
        let usable = Int(min(Int64(frames - skip), maxFrame - startFrame))
        guard usable > 0 else { return }
        let last = Int((startFrame + Int64(usable) - 1) / size)
        if sums.count <= last {
            sums.append(contentsOf: repeatElement(0, count: last + 1 - sums.count))
            counts.append(contentsOf: repeatElement(0, count: last + 1 - counts.count))
        }
        for offset in 0..<usable {
            let frame = skip + offset
            let block = Int((startFrame + Int64(offset)) / size)
            var sum = 0.0
            for channel in 0..<channels {
                let raw = samples[frame * channels + channel]
                let value = raw.isFinite ? Double(raw) : 0.0
                sum += value * value
            }
            sums[block] += sum
            counts[block] += channels
        }
    }

    func finish() -> [Float] {
        return zip(sums, counts).map { $1 > 0 ? Float(($0 / Double($1)).squareRoot()) : 0 }
    }
}

extension AVAudioFile {
    /// Whether `error` is the `Foundation._GenericObjCError` (code 0, `nilError`) thrown by `AVAudioFile.read` when a
    /// compressed decoder reaches actual EOF at or slightly before `length`.
    static func isEOFError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == "Foundation._GenericObjCError" && nsError.code == 0
    }

    /// Reads up to `count` frames into `buffer`, clamped to `length - framePosition` and `buffer.frameCapacity`.
    /// Loops across short reads from compressed decoders until `count` frames are filled or EOF is reached.
    /// Only `_GenericObjCError` code 0 with zero frames decoded is treated as EOF; real I/O or decode errors propagate.
    @discardableResult
    func readFrames(into buffer: AVAudioPCMBuffer, count: AVAudioFrameCount, scratch: AVAudioPCMBuffer? = nil) throws -> AVAudioFrameCount {
        buffer.frameLength = 0
        let available = length - framePosition
        guard available > 0, count > 0, buffer.frameCapacity > 0 else { return 0 }
        let target = min(count, buffer.frameCapacity, AVAudioFrameCount(min(AVAudioFramePosition(AVAudioFrameCount.max), available)))
        guard target > 0 else { return 0 }
        do {
            try read(into: buffer, frameCount: target)
        } catch {
            if AVAudioFile.isEOFError(error) && buffer.frameLength == 0 {
                return 0
            }
            throw error
        }
        var filled = buffer.frameLength
        if filled == 0 || filled >= target {
            return filled
        }
        guard !buffer.format.isInterleaved, let dest = buffer.floatChannelData else { return filled }
        let channels = Int(buffer.format.channelCount)
        var continuation = scratch
        while filled < target && framePosition < length {
            let left = length - framePosition
            let wanted = min(target - filled, AVAudioFrameCount(min(AVAudioFramePosition(AVAudioFrameCount.max), left)))
            guard wanted > 0 else { break }
            let chunk: AVAudioPCMBuffer
            if let existing = continuation {
                chunk = existing
            } else if let allocated = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: wanted) {
                continuation = allocated
                chunk = allocated
            } else {
                break
            }
            let step = min(wanted, chunk.frameCapacity)
            chunk.frameLength = 0
            do {
                try read(into: chunk, frameCount: step)
            } catch {
                if AVAudioFile.isEOFError(error) && chunk.frameLength == 0 {
                    break
                }
                throw error
            }
            let got = chunk.frameLength
            guard got > 0, let src = chunk.floatChannelData else { break }
            for channel in 0..<channels {
                dest[channel].advanced(by: Int(filled)).update(from: src[channel], count: Int(got))
            }
            filled += got
        }
        buffer.frameLength = filled
        return filled
    }
}
