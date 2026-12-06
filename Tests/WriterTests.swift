//
//  WriterTests.swift
//  MovieWriter fed with generated frames and audio in place of a capture: what ends up in the file
//

import AVFoundation
import Foundation

/// Runs `body` with `values` as stored settings. They go into the argument domain, which is searched first and
/// lives in this process only, so nothing is written to any preferences file.
func withSettings<T>(_ values: [String: Any], _ body: () throws -> T) rethrows -> T {
    let defaults = UserDefaults.standard
    let before = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    defaults.setVolatileDomain(values, forName: UserDefaults.argumentDomain)
    defer { defaults.setVolatileDomain(before, forName: UserDefaults.argumentDomain) }
    return try body()
}

/// A 320 x 240 frame as the capture delivers it, a tenth of a second long
func videoFrame(at pts: CMTime, shade: Int = 80) throws -> CMSampleBuffer {
    var made: CVPixelBuffer?
    CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &made)
    let pixels = try require(made, "pixel buffer")
    CVPixelBufferLockBaseAddress(pixels, [])
    if let base = CVPixelBufferGetBaseAddress(pixels) { memset(base, Int32(shade % 256), CVPixelBufferGetDataSize(pixels)) }
    CVPixelBufferUnlockBaseAddress(pixels, [])
    let description = try CMVideoFormatDescription(imageBuffer: pixels)
    let timing = CMSampleTimingInfo(duration: time(0.1), presentationTimeStamp: pts, decodeTimeStamp: .invalid)
    return try CMSampleBuffer(imageBuffer: pixels, formatDescription: description, sampleTiming: timing)
}

/// A writer with what it reported, and the three sources of a capture to feed it from
final class TestRecording {
    /// Times of a capture are those of the host clock, far from zero
    static let base = 5000.0
    let recording: RecordingContext
    let writer: MovieWriter
    var failures = [String]()
    var sessions = 0
    var microphoneEnd: CMTime?
    var systemAudioEnd: CMTime?
    /// The present on the host clock, in seconds after `base`, as the writer reads it. Far ahead unless a test
    /// says otherwise, so only the tests about the present see it.
    var present = 1_000_000.0

    /// `reserved`: the names recordings that are not final yet have taken (`RecorderController.basesInUse`)
    init(folder: String, audioOnly: Bool = false, microphone: Bool = true, settings: [String: Any] = [:], tap: Bool = false, reserved: Set<String> = []) throws {
        let directory = try Suite.folder(folder).path
        recording = withSettings(settings) {
            RecordingContext(audioOnly: audioOnly, recordMic: microphone, fastStart: false, saveDirectory: directory, tap: tap, reserved: reserved)
        }
        writer = MovieWriter(recording: recording, micConverter: microphone ? try require(MicConverter(), "converter") : nil)
        writer.events.failed = { [unowned self] in self.failures.append($0) }
        writer.events.sessionStarted = { [unowned self] in self.sessions += 1 }
        writer.events.microphoneWritten = { [unowned self] end, _ in self.microphoneEnd = end }
        writer.events.systemAudioWritten = { [unowned self] end in self.systemAudioEnd = end }
        writer.presentClock = { [weak self] in self.map { $0.at($0.present) } ?? .invalid }
    }

    func at(_ seconds: Double) -> CMTime { time(TestRecording.base + seconds) }

    func frame(_ seconds: Double, complete: Bool = true) throws {
        writer.write(CaptureSample(kind: .screen(complete: complete), buffer: try videoFrame(at: at(seconds), shade: Int(seconds * 50)), pts: at(seconds)))
    }

    /// A tenth of a second of system audio as ScreenCaptureKit delivers it, stamped `seconds`, that arrived at
    /// `arrival` (not known when nil)
    func systemAudio(_ seconds: Double, arrival: Double? = nil) throws {
        writer.write(CaptureSample(kind: .audio, buffer: try audioBuffer(rate: 48000, channels: 2, frames: 4800, at: at(seconds), amplitude: 0.2),
                                   pts: at(seconds), arrival: arrival.map { at($0) } ?? .invalid))
    }

    /// A tenth of a second from a microphone in the format of a headset in a call
    func microphone(_ seconds: Double, arrival: Double? = nil) throws {
        writer.write(CaptureSample(kind: .microphone, buffer: try audioBuffer(rate: 24000, frames: 2400, at: at(seconds), amplitude: 0.3),
                                   pts: at(seconds), arrival: arrival.map { at($0) } ?? .invalid))
    }

    /// Everything the capture delivers from `start` up to `end`, a tenth of a second at a time and a little
    /// slower than it can be made, since the writer's inputs are those of a live recording
    func feed(from start: Double, to end: Double, video: Bool = true, system: Bool = true, mic: Bool = true) throws {
        var step = 0
        while start + Double(step) / 10 < end - 0.001 {
            let t = start + Double(step) / 10
            if video { try frame(t) }
            if system { try systemAudio(t) }
            if mic { try microphone(t) }
            usleep(15_000)
            step += 1
        }
    }

    /// Calls `step` until `done` says so, for at most 3 seconds: an input of a live recording may refuse what comes too fast
    func until(_ done: () -> Bool, _ step: () -> Void) {
        var tries = 0
        while !done() && tries < 150 {
            step()
            usleep(20_000)
            tries += 1
        }
    }

    /// Finishes and closes the file like the stop path does; returns what the writer handed over
    func close() async throws -> MovieWriter.Finished {
        let finished = writer.finish()
        if let file = finished.writer {
            expectEqual(file.status, .writing, "state of the file when the inputs are finished")
            await file.finishWriting()
            expect(file.status == .completed, "the file closes: \(String(describing: file.error))")
        }
        return finished
    }

    /// Where each track of the written file starts and ends, in seconds: the video tracks, then the audio tracks
    static func tracks(of url: URL) async throws -> (video: [(start: Double, end: Double)], audio: [(start: Double, end: Double)]) {
        let asset = AVURLAsset(url: url)
        func ranges(_ type: AVMediaType) async throws -> [(start: Double, end: Double)] {
            var found = [(start: Double, end: Double)]()
            for track in try await asset.loadTracks(withMediaType: type) {
                let range = try await track.load(.timeRange)
                found.append((CMTimeGetSeconds(range.start), CMTimeGetSeconds(range.end)))
            }
            return found
        }
        return (try await ranges(.video), try await ranges(.audio))
    }
}

/// The container of an audio file by its first bytes, as the extension that names it: "caf", "flac" or "m4a"
func container(of file: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    let head = try handle.read(upToCount: 12) ?? Data()
    if head.starts(with: Data("caff".utf8)) { return "caf" }
    if head.starts(with: Data("fLaC".utf8)) { return "flac" }
    if head.count >= 8, head.subdata(in: 4..<8) == Data("ftyp".utf8) { return "m4a" }
    return "unknown"
}

func writerTests() async {
    await test("Writer: video, system audio and microphone go into one file, all of the same length") {
        let run = try TestRecording(folder: "writer-all", settings: ["remuxAudio": true, "recordWinSound": true])
        let writer = run.writer
        expectEqual(run.recording.rawURL.lastPathComponent.hasSuffix(".recording.mp4"), true, "written under the temporary name")
        try writer.prepareVideo(width: 320, height: 240)
        expect(FileManager.default.fileExists(atPath: run.recording.rawURL.path), "the file is created")
        expect(writer.hasSystemAudio && writer.hasMicrophoneTrack, "both audio tracks")

        // Nothing is taken before the capture is started
        try run.frame(-1)
        expect(writer.sessionStart == nil && writer.lastPTS == nil, "a buffer before the start is ignored")
        writer.startCapturing()
        // The session starts with the first complete frame: audio and frames without a picture before it are left out
        try run.systemAudio(-0.3)
        try run.microphone(-0.3)
        try run.frame(-0.2, complete: false)
        expect(writer.sessionStart == nil, "no session before the first complete frame")
        expect(writer.audioEndPTS == nil && run.microphoneEnd == nil, "and no audio written")
        expect(writer.clockAnchor != nil, "but the clock is known")

        try run.feed(from: 0, to: 3)
        expectEqual(writer.sessionStart, run.at(0), "the session starts at the first complete frame")
        expectEqual(run.sessions, 1, "session started once")
        expectEqual(writer.lastPTS, run.at(3), "end of the timeline")
        expectClose(CMTimeGetSeconds(try require(writer.audioEndPTS, "system audio end")), TestRecording.base + 3, within: 0.11, "system audio written up to the end")
        expect(run.systemAudioEnd == writer.audioEndPTS, "system audio reported to the monitor")
        expect(run.microphoneEnd != nil, "microphone reported to the monitor")

        let finished = try await run.close()
        expect(finished.sessionStarted, "the session had started")
        expect(finished.frame != nil, "a picture of the first frame for the preview")
        expect(!writer.isCapturing, "nothing is taken any more")
        try run.frame(3)
        expect(run.failures.isEmpty, "no failure: \(run.failures)")

        let tracks = try await TestRecording.tracks(of: run.recording.rawURL)
        expectEqual(tracks.video.count, 1, "video tracks")
        expectEqual(tracks.audio.count, 2, "audio tracks: system audio, microphone")
        for (name, track) in [("video", tracks.video.first), ("system audio", tracks.audio.first), ("microphone", tracks.audio.last)] {
            let track = try require(track, name)
            expectClose(track.start, 0, within: 0.1, "\(name) starts with the file")
            expectClose(track.end, 3, within: 0.25, "\(name) is as long as the recording")
        }
        let inspection = await RecordingMixer.inspect(run.recording.rawURL)
        expect(inspection.mixable && !inspection.fragmented, "a closed recording is an ordinary movie the mix can read")
    }

    await test("Writer: a frame that is not later than the one before it is written right after it, never left out") {
        let run = try TestRecording(folder: "writer-old-frame", microphone: false)
        try run.writer.prepareVideo(width: 320, height: 240)
        run.writer.startCapturing()
        try run.frame(0)
        expectEqual(run.writer.videoPTS, run.at(0), "the first frame")
        let step = CMTime(value: 1, timescale: 100)
        // A little slower than they can be made: the input is that of a live recording
        usleep(30_000)
        try run.frame(-0.05)
        expectEqual(run.writer.videoPTS, CMTimeAdd(run.at(0), step), "one stamped before it goes right after it")
        usleep(30_000)
        try run.frame(0)
        expectEqual(run.writer.videoPTS, CMTimeAdd(run.at(0), CMTimeAdd(step, step)), "and one with its time after that")
        usleep(30_000)
        try run.frame(0.05)
        expectEqual(run.writer.videoPTS, run.at(0.05), "a later one is at its own time")
        _ = try await run.close()
        expect(run.failures.isEmpty, "no failure: \(run.failures)")
    }

    await test("Writer: a pause is taken out of every track alike") {
        let run = try TestRecording(folder: "writer-pause")
        let writer = run.writer
        try writer.prepareVideo(width: 320, height: 240)
        writer.startCapturing()
        try run.feed(from: 0, to: 1)
        expect(writer.togglePause(), "paused")
        try run.feed(from: 1, to: 1.5)
        expectEqual(writer.lastPTS, run.at(1), "nothing is taken while paused")
        expect(!writer.togglePause(), "resumed")
        expect(writer.isResume, "the next buffer continues the timeline")
        // Ten seconds later
        try run.feed(from: 11, to: 12)
        expect(!writer.isResume, "continued")
        expectClose(CMTimeGetSeconds(writer.timeOffset), 10, within: 0.001, "the pause is what is taken out")
        expectEqual(writer.lastPTS, run.at(2), "the timeline continues where it left off")
        _ = try await run.close()
        expect(run.failures.isEmpty, "no failure: \(run.failures)")
        let tracks = try await TestRecording.tracks(of: run.recording.rawURL)
        for track in tracks.video + tracks.audio {
            expectClose(track.end, 2, within: 0.25, "two seconds were recorded")
        }
        expectEqual(tracks.audio.count, 2, "audio tracks")
    }

    await test("Writer: a track whose source stops is continued, and a late frame is kept") {
        let run = try TestRecording(folder: "writer-stall")
        let writer = run.writer
        try writer.prepareVideo(width: 320, height: 240)
        writer.startCapturing()
        try run.feed(from: 0, to: 1)
        // Three seconds without anything: what the monitor does at a tick then
        let now = run.at(4)
        let target = run.at(3)
        run.until({ CMTimeGetSeconds(writer.audioEndPTS ?? .zero) >= TestRecording.base + 3 - 0.001 }) { writer.fillSystemAudio(upTo: target) }
        expectClose(CMTimeGetSeconds(try require(writer.audioEndPTS, "system audio end")), TestRecording.base + 3, within: 0.001, "system audio continued with silence")
        expect(run.systemAudioEnd != writer.audioEndPTS, "silence does not count as system audio that arrived")
        let converter = try require(writer.micConverter, "converter")
        run.until({ converter.lag(behind: target) < 0.001 }) { writer.fillMicrophone(upTo: target) }
        expectClose(converter.lag(behind: target), 0, within: 0.001, "microphone continued with silence")
        run.until({ writer.videoPTS == run.at(3.5) }) { writer.repeatVideoFrame(at: now) }
        expectEqual(writer.videoPTS, run.at(3.5), "the last frame is written again, half a second in the past")
        writer.repeatVideoFrame(at: now)
        expectEqual(writer.videoPTS, run.at(3.5), "not again within a second")
        // A new picture with a time just before the repeated frame goes right after it
        try run.frame(3.3)
        expectEqual(writer.videoPTS, CMTimeAdd(run.at(3.5), CMTime(value: 1, timescale: 100)), "a frame that is only just behind is moved, not lost")
        try run.frame(2.0)
        expectEqual(writer.videoPTS, CMTimeAdd(run.at(3.5), CMTime(value: 2, timescale: 100)), "nor is one that is more than a second behind")
        _ = try await run.close()
        expect(run.failures.isEmpty, "no failure: \(run.failures)")
        let tracks = try await TestRecording.tracks(of: run.recording.rawURL)
        let video = try require(tracks.video.first, "video")
        expect(video.end > 3.4, "video reaches the repeated frame: \(video.end)")
        expect(try require(tracks.audio.first, "system audio").end > 3.2, "system audio track is padded to the end of the recording")
        expect(try require(tracks.audio.last, "microphone").end > 3.2, "the microphone track is padded to the end of the recording")
    }

    await test("Writer: a muted microphone is written as silence of the same length, and comes back at its own time") {
        let run = try TestRecording(folder: "writer-mute")
        let writer = run.writer
        let converter = try require(writer.micConverter, "converter")
        let rate = Double(MicConverter.sampleRate)
        try writer.prepareVideo(width: 320, height: 240)
        writer.startCapturing()
        try run.feed(from: 0, to: 1)
        let before = converter.buffersIn
        expectEqual(converter.silenceFrames, 0, "no silence while the microphone delivers")

        // A mute as short as one buffer: what follows it must not move up into its place
        writer.setMicrophoneMuted(true)
        expect(writer.isMicrophoneMuted, "muted")
        try run.feed(from: 1, to: 1.1)
        expectEqual(converter.buffersIn, before, "a muted buffer does not reach the track")
        writer.setMicrophoneMuted(false)
        try run.feed(from: 1.1, to: 2)
        expectClose(Double(converter.silenceFrames) / rate, 0.1, within: 0.02, "the muted tenth of a second is silence")
        // The resampler hands its output on in blocks, so the end of the track is up to a block behind
        expectClose(converter.lag(behind: run.at(2)), 0, within: 0.05, "and the track is where the recording is")

        // A longer one: the microphone goes on delivering, the monitor keeps the track going a second behind
        writer.setMicrophoneMuted(true)
        try run.feed(from: 2, to: 4)
        expectEqual(converter.buffersIn, before + 9, "nothing of the microphone is taken while muted")
        run.until({ converter.lag(behind: run.at(3)) < 0.001 }) { writer.fillMicrophone(upTo: run.at(3)) }
        expectClose(converter.lag(behind: run.at(3)), 0, within: 0.001, "the track is continued with silence")
        expect(run.microphoneEnd.map { CMTimeGetSeconds($0) < TestRecording.base + 2.05 } ?? false, "which is not reported as microphone audio")
        writer.setMicrophoneMuted(false)
        try run.feed(from: 4, to: 5)
        expectClose(Double(converter.silenceFrames) / rate, 2.1, within: 0.05, "silence for as long as it was muted")
        expectClose(Double(converter.framesWritten) / rate, 2.9, within: 0.1, "real audio before, between and after")
        expectClose(converter.lag(behind: run.at(5)), 0, within: 0.05, "the microphone is back at its own time")
        expectEqual(converter.buffersDropped, 0, "nothing was dropped on the way back")

        _ = try await run.close()
        expect(run.failures.isEmpty, "no failure: \(run.failures)")
        let tracks = try await TestRecording.tracks(of: run.recording.rawURL)
        let microphone = try require(tracks.audio.last, "microphone")
        expectClose(microphone.start, 0, within: 0.1, "the microphone track starts with the file")
        expectClose(microphone.end, 5, within: 0.25, "and is as long as the recording, the mute included")
        expect(RecLog.lines.contains("Microphone muted by the user") && RecLog.lines.contains("Microphone unmuted by the user"), "the log says that the silence was asked for")

        let plain = try TestRecording(folder: "writer-mute-none", microphone: false)
        plain.writer.setMicrophoneMuted(true)
        expect(!plain.writer.isMicrophoneMuted, "a recording without a microphone has nothing to mute")
    }

    await test("Writer: without a complete frame there is no session, and a failure is reported once") {
        let run = try TestRecording(folder: "writer-empty", settings: ["remuxAudio": true, "recordWinSound": true])
        let writer = run.writer
        try writer.prepareVideo(width: 320, height: 240)
        expect(writer.hasSystemAudio && writer.hasMicrophoneTrack, "video with both audio tracks, as a mixed meeting recording")
        writer.startCapturing()
        try run.feed(from: 0, to: 0.5, video: false)
        try run.frame(0.5, complete: false)
        writer.fillSystemAudio(upTo: run.at(5))
        writer.fillMicrophone(upTo: run.at(5))
        writer.repeatVideoFrame(at: run.at(5))
        expect(writer.sessionStart == nil && writer.audioEndPTS == nil && writer.videoPTS == nil, "nothing is written without a session")
        expect(writer.checkWriter(), "the file is fine")
        writer.fail("first")
        writer.fail("second")
        expectEqual(run.failures, ["first"], "one report")
        expect(!writer.isCapturing, "and nothing is taken after it")
        try run.frame(1)
        expect(writer.sessionStart == nil, "not even a frame")
        let finished = writer.finish()
        expect(!finished.sessionStarted, "the stop path is told that nothing was recorded")
        expect(finished.frame == nil, "no picture")
        expect(finished.writer == nil, "nothing to close")
        // Once its inputs are finished, a cancelled AVAssetWriter leaves its empty file behind
        expect(!FileManager.default.fileExists(atPath: run.recording.rawURL.path), "the empty file is removed")
        expect(MovieWriter.writeFailure(nil).hasPrefix("The recording could not be written"), "text of a write failure")
    }

    await test("Writer: a start that is discarded leaves no file") {
        let run = try TestRecording(folder: "writer-cancel", microphone: false)
        try run.writer.prepareVideo(width: 320, height: 240)
        expect(!run.writer.hasMicrophoneTrack, "no microphone track without a microphone")
        expectEqual(run.recording.rawURL, run.recording.finalURL, "and no temporary name")
        expect(FileManager.default.fileExists(atPath: run.recording.rawURL.path), "created")
        run.writer.cancel()
        expect(!FileManager.default.fileExists(atPath: run.recording.rawURL.path), "removed")
        let untouched = try TestRecording(folder: "writer-none")
        let finished = untouched.writer.finish()
        expect(finished.writer == nil && !finished.sessionStarted, "a recording that never created its file has none to save")
    }

    await test("Writer: a picture without width or height is refused before any file exists") {
        for (width, height) in [(0, 0), (0, 240), (320, 0)] {
            let run = try TestRecording(folder: "writer-empty-\(width)x\(height)", microphone: false)
            let message = await expectThrows("\(width) x \(height)") { try run.writer.prepareVideo(width: width, height: height) }
            expect(message.contains("larger area"), "the reason says what to do: \(message)")
            expect(!FileManager.default.fileExists(atPath: run.recording.rawURL.path), "no file for \(width) x \(height)")
            expect(run.writer.finish().writer == nil, "nothing to close for \(width) x \(height)")
        }
    }

    await test("Writer: Save Frame gets the last frame written, as a copy that holds no surface of the stream") {
        let run = try TestRecording(folder: "writer-picture", microphone: false)
        let writer = run.writer
        try writer.prepareVideo(width: 320, height: 240)
        writer.startCapturing()
        expect(writer.currentPicture() == nil, "no picture before the session")
        let delivered = try videoFrame(at: run.at(0), shade: 120)
        writer.write(CaptureSample(kind: .screen(complete: true), buffer: delivered, pts: run.at(0)))
        let picture = try require(writer.currentPicture(), "the frame written")
        expect(picture.imageBuffer !== delivered.imageBuffer, "pixels of its own")
        let pixels = try require(picture.imageBuffer, "pixels")
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        let first = CVPixelBufferGetBaseAddress(pixels).map { $0.load(as: UInt8.self) }
        CVPixelBufferUnlockBaseAddress(pixels, .readOnly)
        expectEqual(first, 120, "the same picture")
        expect(writer.togglePause(), "paused")
        expect(writer.currentPicture() == nil, "none while paused: what is on screen then is not the last frame written")
        expect(!writer.togglePause(), "resumed")
        _ = try await run.close()
    }

    await test("Writer: an audio-only recording stopped before any system audio leaves no package") {
        let run = try TestRecording(folder: "writer-audio-empty", audioOnly: true)
        try run.writer.prepareAudio()
        run.writer.startCapturing()
        try run.microphone(0)
        expect(FileManager.default.fileExists(atPath: run.recording.rawURL.path), "the package exists while recording")
        let finished = run.writer.finish()
        expect(!finished.sessionStarted && finished.writer == nil, "nothing to close")
        expect(!FileManager.default.fileExists(atPath: run.recording.rawURL.path), "the empty package is removed")
    }

    await test("Writer: a file already at the recording's name is neither written over nor removed") {
        for (audioOnly, microphone) in [(false, false), (true, false), (true, true)] {
            let run = try TestRecording(folder: "writer-taken-\(audioOnly)-\(microphone)", audioOnly: audioOnly, microphone: microphone)
            let earlier = Data("an earlier recording".utf8)
            try earlier.write(to: run.recording.rawURL)
            await expectThrows("audio-only \(audioOnly), microphone \(microphone)") {
                if audioOnly { try run.writer.prepareAudio() } else { try run.writer.prepareVideo(width: 320, height: 240) }
            }
            run.writer.cancel()
            expectEqual(try Data(contentsOf: run.recording.rawURL), earlier, "the earlier file is untouched (audio-only \(audioOnly), microphone \(microphone))")
        }
        let run = try TestRecording(folder: "writer-own-package", audioOnly: true, microphone: true)
        try run.writer.prepareAudio()
        expect(FileManager.default.fileExists(atPath: run.recording.rawURL.path), "the package is created")
        run.writer.cancel()
        expect(!FileManager.default.fileExists(atPath: run.recording.rawURL.path), "and removed with the start")
    }

    await test("Writer: an audio-only recording with a microphone is a package of two files of the same length") {
        let run = try TestRecording(folder: "writer-audio", audioOnly: true, settings: ["remuxAudio": false])
        let writer = run.writer
        let recording = run.recording
        expectEqual(recording.rawURL.pathExtension, "qma", "a package")
        try writer.prepareAudio()
        let info = try QmaInfo.read(package: recording.rawURL)
        expectEqual(info, QmaInfo(format: "m4a", encoder: "aac", exportMP3: false, sysVol: 1, micVol: 1), "what the package says about itself")
        expectEqual(info.systemAudio(in: recording.rawURL), recording.systemAudioURL, "where it says its system audio is")
        expectEqual(info.microphone(in: recording.rawURL), recording.micAudioURL, "and its microphone")
        writer.startCapturing()
        try run.microphone(-0.1)
        try run.frame(-0.1)
        expect(writer.sessionStart == nil, "the session waits for system audio")
        try run.feed(from: 0, to: 1, video: false)
        expectEqual(writer.sessionStart, run.at(0), "the first system audio starts it")
        // Half a second of system audio is missing: it is written as silence, or the rest would be early
        try run.feed(from: 1, to: 1.5, video: false, system: false)
        try run.feed(from: 1.5, to: 2, video: false)
        expectClose(CMTimeGetSeconds(try require(writer.audioEndPTS, "system audio end")), TestRecording.base + 2, within: 0.001, "system audio is as long as the time that passed")
        _ = try await run.close()
        expect(run.failures.isEmpty, "no failure: \(run.failures)")
        let system = try await TestMovie.seconds(of: try require(recording.systemAudioURL, "system audio file"))
        let microphone = try await TestMovie.seconds(of: try require(recording.micAudioURL, "microphone file"))
        expectClose(system, 2, within: 0.15, "system audio file")
        expectClose(microphone, 2, within: 0.15, "microphone file")
    }

    await test("Writer: every audio format records audio-only files that open, with and without a microphone") {
        for audioFormat in ["aac", "alac", "flac", "opus", "mp3"] {
            for videoFormat in ["mp4", "mov"] {
                for microphone in [false, true] {
                    let what = "\(audioFormat), video format \(videoFormat), \(microphone ? "with" : "without") microphone"
                    let run = try TestRecording(folder: "writer-formats-\(audioFormat)-\(videoFormat)-\(microphone)", audioOnly: true, microphone: microphone,
                                                settings: ["audioFormat": audioFormat, "videoFormat": videoFormat, "remuxAudio": false])
                    try run.writer.prepareAudio()
                    run.writer.startCapturing()
                    try run.feed(from: 0, to: 1, video: false, mic: microphone)
                    _ = try await run.close()
                    expect(run.failures.isEmpty, "\(what): no failure: \(run.failures)")
                    var files = [try require(run.recording.systemAudioURL, "system audio file")]
                    if microphone { files.append(try require(run.recording.micAudioURL, "microphone file")) }
                    for file in files {
                        do {
                            let read = try AVAudioFile(forReading: file)
                            expectClose(Double(read.length) / read.fileFormat.sampleRate, 1, within: 0.15, "\(what): length of \(file.lastPathComponent)")
                        } catch {
                            expect(false, "\(what): \(file.lastPathComponent) does not open: \(error)")
                        }
                        // Tools that go by the extension must find the container it names
                        expectEqual(try container(of: file), file.pathExtension, "\(what): container of \(file.lastPathComponent)")
                    }
                }
            }
        }
    }

    await test("Writer: audio settings follow the format, and an unknown one is written as AAC") {
        func format(_ settings: [String: Any]) -> AudioFormatID? { settings[AVFormatIDKey] as? AudioFormatID }
        let aac = MovieWriter.audioSettings(format: "aac", quality: 192, videoFormat: "mp4")
        expectEqual(format(aac), kAudioFormatMPEG4AAC, "aac")
        expectEqual(aac[AVEncoderBitRateKey] as? Int, 192_000, "bit rate")
        expectEqual(aac[AVSampleRateKey] as? Int, 48000, "48 kHz")
        expectEqual(aac[AVNumberOfChannelsKey] as? Int, 2, "stereo")
        expectEqual(format(MovieWriter.audioSettings(format: "mp3", quality: 128, videoFormat: "mp4")), kAudioFormatMPEG4AAC, "MP3 is recorded as AAC")
        expectEqual(format(MovieWriter.audioSettings(format: "alac", quality: 128, videoFormat: "mp4")), kAudioFormatAppleLossless, "alac")
        expectEqual(format(MovieWriter.audioSettings(format: "flac", quality: 128, videoFormat: "mp4")), kAudioFormatFLAC, "flac")
        expectEqual(format(MovieWriter.audioSettings(format: "opus", quality: 128, videoFormat: "mov")), kAudioFormatOpus, "opus in a .mov")
        expectEqual(format(MovieWriter.audioSettings(format: "opus", quality: 128, videoFormat: "mp4")), kAudioFormatMPEG4AAC, "opus does not go into an .mp4")
        expectEqual(format(MovieWriter.audioSettings(format: "opus", quality: 128, videoFormat: nil)), kAudioFormatOpus, "opus in an audio file, whatever the video format")
        expectEqual(format(MovieWriter.audioSettings(format: "wma", quality: 128, videoFormat: "mp4")), kAudioFormatMPEG4AAC, "an unknown format")
    }

    await test("Writer: asPCMBuffer retains backing memory and rejects non-float32 formats") {
        func makePCM() throws -> AVAudioPCMBuffer {
            let sample = try audioBuffer(rate: 48000, channels: 2, frames: 480, at: time(0), amplitude: 0.4)
            return try require(sample.asPCMBuffer, "float32 non-interleaved converts")
        }
        let pcm = try makePCM()
        let channels = try require(pcm.floatChannelData, "float channel data")
        var peakValue: Float = 0
        for i in 0..<Int(pcm.frameLength) { peakValue = max(peakValue, abs(channels[0][i])) }
        expectClose(Double(peakValue), 0.4, within: 0.05, "retained blockBuffer keeps audio intact after CMSampleBuffer is released")

        // Build an int16 sample buffer and ensure asPCMBuffer returns nil
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
            mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0
        )
        var desc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &desc)
        let formatDesc = try require(desc, "int16 format desc")
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000), presentationTimeStamp: time(0), decodeTimeStamp: .invalid)
        CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil, formatDescription: formatDesc, sampleCount: 4, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
        let int16Sample = try require(sample, "int16 sample")
        var values: [Int16] = [0, 0, 0, 0]
        values.withUnsafeMutableBytes { raw in
            var abl = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
            CMSampleBufferSetDataBufferFromAudioBufferList(int16Sample, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, bufferList: &abl)
        }
        expect(int16Sample.asPCMBuffer == nil, "asPCMBuffer rejects int16 PCM")
    }

    await test("Writer: peak(of:) accurately detects zeros and signal on int16, int24, and int32 PCM") {
        func makeIntPCM(bits: UInt32, channels: UInt32, interleaved: Bool, buffers: [Data], frames: Int) throws -> CMSampleBuffer {
            let bytesPerSample = bits / 8
            var asbd = AudioStreamBasicDescription(
                mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | (interleaved ? 0 : kAudioFormatFlagIsNonInterleaved),
                mBytesPerPacket: interleaved ? bytesPerSample * channels : bytesPerSample,
                mFramesPerPacket: 1,
                mBytesPerFrame: interleaved ? bytesPerSample * channels : bytesPerSample,
                mChannelsPerFrame: channels, mBitsPerChannel: bits, mReserved: 0
            )
            var desc: CMAudioFormatDescription?
            let st1 = CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &desc)
            guard st1 == noErr, let formatDesc = desc else { throw TestError("format desc \(st1)") }
            var out: CMSampleBuffer?
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000), presentationTimeStamp: time(0), decodeTimeStamp: .invalid)
            let st2 = CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil, formatDescription: formatDesc, sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &out)
            guard st2 == noErr, let created = out else { throw TestError("sample create \(st2)") }
            let list = AudioBufferList.allocate(maximumBuffers: buffers.count)
            defer { free(list.unsafeMutablePointer) }
            var allocations = [UnsafeMutableRawPointer]()
            defer { allocations.forEach { $0.deallocate() } }
            for (index, data) in buffers.enumerated() {
                let ptr = UnsafeMutableRawPointer.allocate(byteCount: max(1, data.count), alignment: 4)
                allocations.append(ptr)
                data.withUnsafeBytes { raw in
                    if let base = raw.baseAddress, !data.isEmpty { ptr.copyMemory(from: base, byteCount: data.count) }
                }
                list[index] = AudioBuffer(mNumberChannels: interleaved ? channels : 1, mDataByteSize: UInt32(data.count), mData: ptr)
            }
            let st3 = CMSampleBufferSetDataBufferFromAudioBufferList(created, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, bufferList: list.unsafePointer)
            guard st3 == noErr else { throw TestError("set data \(st3)") }
            return created
        }

        // Int16 interleaved zeros and non-zero
        let i16Zero = try makeIntPCM(bits: 16, channels: 2, interleaved: true, buffers: [Data(count: 16)], frames: 4)
        expectEqual(MovieWriter.peak(of: i16Zero), 0, "int16 all-zero buffer reports peak 0")
        var i16Vals: [Int16] = [0, 16384, -8192, 0]
        let i16Sig = try makeIntPCM(bits: 16, channels: 2, interleaved: true, buffers: [Data(bytes: &i16Vals, count: i16Vals.count * 2)], frames: 2)
        expectClose(Double(MovieWriter.peak(of: i16Sig)), 0.5, within: 0.001, "int16 peak 16384/32768 = 0.5")

        // Int32 non-interleaved zeros and non-zero
        let i32Zero = try makeIntPCM(bits: 32, channels: 2, interleaved: false, buffers: [Data(count: 16), Data(count: 16)], frames: 4)
        expectEqual(MovieWriter.peak(of: i32Zero), 0, "int32 all-zero buffer reports peak 0")
        var ch0: [Int32] = [0, 0]
        var ch1: [Int32] = [0, -1_073_741_824]
        let i32Sig = try makeIntPCM(bits: 32, channels: 2, interleaved: false, buffers: [Data(bytes: &ch0, count: 8), Data(bytes: &ch1, count: 8)], frames: 2)
        expectClose(Double(MovieWriter.peak(of: i32Sig)), 0.5, within: 0.001, "int32 peak = 0.5")

        // Int24 packed 3-byte mono zeros and non-zero
        let i24Zero = try makeIntPCM(bits: 24, channels: 1, interleaved: true, buffers: [Data(count: 12)], frames: 4)
        expectEqual(MovieWriter.peak(of: i24Zero), 0, "int24 packed all-zero buffer reports peak 0")
        // +4_194_304 = 0x400000 in 24-bit little-endian = [0x00, 0x00, 0x40] -> 0.5
        let i24Data = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x40])
        let i24Sig = try makeIntPCM(bits: 24, channels: 1, interleaved: true, buffers: [i24Data], frames: 2)
        expectClose(Double(MovieWriter.peak(of: i24Sig)), 0.5, within: 0.001, "int24 packed peak = 0.5")
    }

    await test("Writer: audio-only initial phase offset pads leading silence without triggering bogus TapDrift") {
        RecLog.lines = []
        let run = try TestRecording(folder: "writer-audio-phase", audioOnly: true, microphone: false, settings: ["recordWinSound": true, "audioFormat": "alac"], tap: true)
        let writer = run.writer
        try writer.prepareAudio()
        writer.startCapturing()
        // System audio starts at t = 0; call audio starts 40 ms later (within gapTolerance = 100 ms)
        for index in 0..<20 {
            let t = Double(index) * 0.1
            let sys = try audioBuffer(rate: 48000, channels: 2, frames: 4800, at: run.at(t), amplitude: 0.2)
            writer.write(CaptureSample(kind: .audio, buffer: sys, pts: run.at(t), arrival: run.at(t + 0.1)))
            let callT = t + 0.04
            let call = try audioBuffer(rate: 48000, channels: 2, frames: 4800, at: run.at(callT), amplitude: 0.2)
            writer.write(CaptureSample(kind: .callAudio, buffer: call, pts: run.at(callT), arrival: run.at(callT + 0.1)))
        }
        _ = try await run.close()
        expect(run.failures.isEmpty, "no failure: \(run.failures)")
        expect(RecLog.lines.allSatisfy { !$0.contains("parts in a million") && !$0.contains("sample is added") && !$0.contains("sample is taken out") }, "no bogus TapDrift logged: \(RecLog.lines)")
        let callFile = try require(run.recording.callAudioURL, "call audio file")
        let callSeconds = try await TestMovie.seconds(of: callFile)
        // 40 ms leading silence + 2.0 s audio = 2.04 s
        expectClose(callSeconds, 2.04, within: 0.02, "call audio padded by exact 40 ms leading silence")
    }

    await test("Writer: finish() pads system/backup/video without extending tapSpans, and incomplete frames do not consume resume") {
        let run = try TestRecording(folder: "writer-finish-pad", microphone: false, settings: ["remuxAudio": true, "recordWinSound": true], tap: true)
        let writer = run.writer
        try writer.prepareVideo(width: 321, height: 241) // Odd dimensions rounded to even
        writer.startCapturing()
        // 1 s of video + tap + backup, then video stalls (static screen) while backup runs to 3.0 s and tap stops at 1.0 s
        for index in 0..<10 {
            let t = Double(index) * 0.1
            try run.frame(t)
            let tap = try audioBuffer(rate: 48000, channels: 2, frames: 4800, at: run.at(t), amplitude: 0.2)
            writer.write(CaptureSample(kind: .audio, buffer: tap, pts: run.at(t), arrival: run.at(t + 0.1)))
            let bkp = try audioBuffer(rate: 48000, channels: 2, frames: 4800, at: run.at(t), amplitude: 0.2)
            writer.write(CaptureSample(kind: .backupAudio, buffer: bkp, pts: run.at(t), arrival: run.at(t + 0.1)))
            usleep(15_000)
        }
        // Pause & resume: an incomplete frame arriving right after resume must not consume isResume or advance lastPTS
        expect(writer.togglePause(), "paused")
        expect(!writer.togglePause(), "resumed")
        expect(writer.isResume, "waiting for first real buffer after resume")
        try run.frame(50, complete: false)
        expect(writer.isResume, "incomplete frame did not consume isResume")
        expectClose(CMTimeGetSeconds(try require(writer.lastPTS, "lastPTS")), TestRecording.base + 1.0, within: 0.05, "incomplete frame did not advance lastPTS")

        // Resume at t = 1.0 with backup audio continuing to 3.0 s while video stays static at 1.0 s (diff = 2.0 s > 1.5 s)
        for index in 10..<30 {
            let t = Double(index) * 0.1
            let bkp = try audioBuffer(rate: 48000, channels: 2, frames: 4800, at: run.at(t), amplitude: 0.2)
            writer.write(CaptureSample(kind: .backupAudio, buffer: bkp, pts: run.at(t), arrival: run.at(t + 0.1)))
            usleep(15_000)
        }
        _ = try await run.close()
        expect(run.failures.isEmpty, "no failure: \(run.failures)")
        let tracks = try await TestRecording.tracks(of: run.recording.rawURL)
        let video = try require(tracks.video.first, "video")
        expectClose(video.end, 3.0, within: 0.25, "static video repeated at finish to match audio")
        expectClose(try require(tracks.audio.first, "tap").end, 3.0, within: 0.25, "tap track padded to stopEnd")
        let spans = try require(TapSpans.read(try require(run.recording.tapSpansURL, "tap spans")), "spans")
        expectEqual(spans.spans.count, 1, "one alive span")
        expectClose(spans.spans.first?.end ?? 0, 1.0, within: 0.02, "finish padding did not falsely mark tap alive past 1.0 s")

        // HEVC withAlpha in .mp4 container must still prepare & close without throwing
        let mp4Alpha = try TestRecording(folder: "writer-mp4-alpha", microphone: false, settings: ["videoFormat": "mp4", "encoder": "h265", "withAlpha": true])
        try mp4Alpha.writer.prepareVideo(width: 320, height: 240)
        mp4Alpha.writer.startCapturing()
        try mp4Alpha.frame(0)
        _ = try await mp4Alpha.close()
        expect(mp4Alpha.failures.isEmpty, "mp4 with withAlpha succeeds (falls back to non-alpha HEVC): \(mp4Alpha.failures)")
    }

    await test("Writer: peak(of:) rejects unpacked or malformed bytesPerSample and decodes 24-bit unpacked PCM") {
        func makeCustomPCM(flags: AudioFormatFlags, bits: UInt32, bytesPerFrame: UInt32, channels: UInt32, buffers: [Data], frames: Int) throws -> CMSampleBuffer {
            var asbd = AudioStreamBasicDescription(
                mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: flags,
                mBytesPerPacket: bytesPerFrame,
                mFramesPerPacket: 1,
                mBytesPerFrame: bytesPerFrame,
                mChannelsPerFrame: channels, mBitsPerChannel: bits, mReserved: 0
            )
            var desc: CMAudioFormatDescription?
            let st1 = CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &desc)
            guard st1 == noErr, let formatDesc = desc else { throw TestError("format desc \(st1)") }
            var out: CMSampleBuffer?
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000), presentationTimeStamp: time(0), decodeTimeStamp: .invalid)
            if bytesPerFrame == 0 {
                let totalBytes = buffers.first?.count ?? 16
                var block: CMBlockBuffer?
                let stB = CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: totalBytes, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: totalBytes, flags: 0, blockBufferOut: &block)
                guard stB == noErr, let block else { throw TestError("block create \(stB)") }
                _ = CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0, dataLength: totalBytes)
                let st2 = CMSampleBufferCreate(allocator: nil, dataBuffer: block, dataReady: true, makeDataReadyCallback: nil, refcon: nil, formatDescription: formatDesc, sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &out)
                guard st2 == noErr, let created = out else { throw TestError("sample create \(st2)") }
                return created
            }
            let st2 = CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil, formatDescription: formatDesc, sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &out)
            guard st2 == noErr, let created = out else { throw TestError("sample create \(st2)") }
            let list = AudioBufferList.allocate(maximumBuffers: buffers.count)
            defer { free(list.unsafeMutablePointer) }
            var allocations = [UnsafeMutableRawPointer]()
            defer { allocations.forEach { $0.deallocate() } }
            let interleaved = (flags & kAudioFormatFlagIsNonInterleaved) == 0
            for (index, data) in buffers.enumerated() {
                let ptr = UnsafeMutableRawPointer.allocate(byteCount: max(1, data.count), alignment: 4)
                allocations.append(ptr)
                data.withUnsafeBytes { raw in
                    if let base = raw.baseAddress, !data.isEmpty { ptr.copyMemory(from: base, byteCount: data.count) }
                }
                list[index] = AudioBuffer(mNumberChannels: interleaved ? channels : 1, mDataByteSize: UInt32(data.count), mData: ptr)
            }
            let st3 = CMSampleBufferSetDataBufferFromAudioBufferList(created, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, bufferList: list.unsafePointer)
            guard st3 == noErr else { throw TestError("set data \(st3)") }
            return created
        }

        // Unpacked int16 (16-bit samples in 4-byte slots): must fall back to 1 instead of striding across padding
        let unpacked16 = try makeCustomPCM(flags: kAudioFormatFlagIsSignedInteger, bits: 16, bytesPerFrame: 4, channels: 1, buffers: [Data(count: 16)], frames: 4)
        expectEqual(MovieWriter.peak(of: unpacked16), 1, "unpacked int16 falls back to 1")
        // Unpacked float32 (bytesPerFrame = 8) and int32 (bytesPerFrame = 8): must fall back to 1
        let unpackedF32 = try makeCustomPCM(flags: kAudioFormatFlagIsFloat, bits: 32, bytesPerFrame: 8, channels: 1, buffers: [Data(count: 32)], frames: 4)
        expectEqual(MovieWriter.peak(of: unpackedF32), 1, "unpacked float32 falls back to 1")
        let unpackedI32 = try makeCustomPCM(flags: kAudioFormatFlagIsSignedInteger, bits: 32, bytesPerFrame: 8, channels: 1, buffers: [Data(count: 32)], frames: 4)
        expectEqual(MovieWriter.peak(of: unpackedI32), 1, "unpacked int32 falls back to 1")
        // Malformed bytesPerFrame = 0 or non-divisible interleaved frame size: must fall back to 1
        let zeroStride = try makeCustomPCM(flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, bits: 32, bytesPerFrame: 0, channels: 1, buffers: [Data(count: 16)], frames: 4)
        expectEqual(MovieWriter.peak(of: zeroStride), 1, "mBytesPerFrame == 0 falls back to 1")
        let oddInterleaved = try makeCustomPCM(flags: kAudioFormatFlagIsSignedInteger, bits: 16, bytesPerFrame: 5, channels: 2, buffers: [Data(count: 20)], frames: 4)
        expectEqual(MovieWriter.peak(of: oddInterleaved), 1, "non-divisible interleaved mBytesPerFrame falls back to 1")

        // Valid 24-bit unpacked 4-byte low-aligned and high-aligned
        let lowZero = try makeCustomPCM(flags: kAudioFormatFlagIsSignedInteger, bits: 24, bytesPerFrame: 4, channels: 1, buffers: [Data(count: 8)], frames: 2)
        expectEqual(MovieWriter.peak(of: lowZero), 0, "int24 4-byte low-aligned zeros report 0")
        var lowVal: Int32 = 0x0040_0000
        let lowSig = try makeCustomPCM(flags: kAudioFormatFlagIsSignedInteger, bits: 24, bytesPerFrame: 4, channels: 1, buffers: [Data(bytes: &lowVal, count: 4)], frames: 1)
        expectClose(Double(MovieWriter.peak(of: lowSig)), 0.5, within: 0.001, "int24 4-byte low-aligned peak = 0.5")

        let highFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsAlignedHigh
        let highZero = try makeCustomPCM(flags: highFlags, bits: 24, bytesPerFrame: 4, channels: 1, buffers: [Data(count: 8)], frames: 2)
        expectEqual(MovieWriter.peak(of: highZero), 0, "int24 4-byte high-aligned zeros report 0")
        var highVal: Int32 = 0x4000_0000
        let highSig = try makeCustomPCM(flags: highFlags, bits: 24, bytesPerFrame: 4, channels: 1, buffers: [Data(bytes: &highVal, count: 4)], frames: 1)
        expectClose(Double(MovieWriter.peak(of: highSig)), 0.5, within: 0.001, "int24 4-byte high-aligned peak = 0.5")
    }

    await test("Writer: AppSettings.usesHEVC, frozen RecordingContext, and prepareVideo with HDR and MOV alpha") {
        withSettings(["encoder": "h264", "recordHDR": false, "withAlpha": false]) {
            expect(!AppSettings.usesHEVC, "H.264 SDR without alpha does not use HEVC")
        }
        withSettings(["encoder": "h264", "recordHDR": true, "withAlpha": false]) {
            expect(AppSettings.usesHEVC, "HDR forces HEVC")
        }
        withSettings(["encoder": "h264", "recordHDR": false, "withAlpha": true]) {
            expect(AppSettings.usesHEVC, "withAlpha forces HEVC")
        }
        withSettings(["encoder": "h265", "recordHDR": false, "withAlpha": false]) {
            expect(AppSettings.usesHEVC, "H.265 encoder uses HEVC")
        }

        // Frozen on RecordingContext: mutating UserDefaults afterwards does not change the recording
        let frozenFolder = try Suite.folder("writer-frozen-context").path
        let frozen = withSettings(["encoder": "h264", "recordHDR": true, "withAlpha": false]) {
            RecordingContext(audioOnly: false, recordMic: false, fastStart: false, saveDirectory: frozenFolder)
        }
        withSettings(["encoder": "h264", "recordHDR": false, "withAlpha": true]) {
            expect(frozen.recordHDR, "frozen recordHDR stays true")
            expect(!frozen.withAlpha, "frozen withAlpha stays false")
            expect(frozen.usesHEVC, "frozen usesHEVC stays true")
        }

        // prepareVideo with HDR (even when encoder setting is h264) produces HEVC output
        RecLog.lines = []
        let hdrRun = try TestRecording(folder: "writer-hdr", microphone: false, settings: ["encoder": "h264", "recordHDR": true, "withAlpha": false, "videoFormat": "mp4"])
        // Mutate settings before prepareVideo to prove prepareVideo uses frozen RecordingContext
        try withSettings(["encoder": "h264", "recordHDR": false, "withAlpha": false]) {
            try hdrRun.writer.prepareVideo(width: 320, height: 240)
        }
        hdrRun.writer.startCapturing()
        try hdrRun.frame(0)
        try hdrRun.frame(0.1)
        _ = try await hdrRun.close()
        expect(hdrRun.failures.isEmpty, "HDR recording closes cleanly: \(hdrRun.failures)")
        expect(RecLog.lines.contains { $0.contains("H.265") }, "HDR logged H.265: \(RecLog.lines)")
        let hdrTracks = try await AVURLAsset(url: hdrRun.recording.rawURL).loadTracks(withMediaType: .video)
        let hdrDesc = try await require(hdrTracks.first, "HDR video track").load(.formatDescriptions).first
        expectEqual(hdrDesc.map { CMFormatDescriptionGetMediaSubType($0) }, kCMVideoCodecType_HEVC, "HDR track uses HEVC")

        // prepareVideo with MOV + withAlpha (even when encoder setting is h264) produces HEVC with Alpha
        RecLog.lines = []
        let alphaRun = try TestRecording(folder: "writer-mov-alpha", microphone: false, settings: ["encoder": "h264", "recordHDR": false, "withAlpha": true, "videoFormat": "mov"])
        try withSettings(["encoder": "h264", "recordHDR": false, "withAlpha": false]) {
            try alphaRun.writer.prepareVideo(width: 320, height: 240)
        }
        alphaRun.writer.startCapturing()
        try alphaRun.frame(0)
        try alphaRun.frame(0.1)
        _ = try await alphaRun.close()
        expect(alphaRun.failures.isEmpty, "MOV alpha recording closes cleanly: \(alphaRun.failures)")
        expect(RecLog.lines.contains { $0.contains("H.265") }, "MOV alpha logged H.265: \(RecLog.lines)")
        let alphaTracks = try await AVURLAsset(url: alphaRun.recording.rawURL).loadTracks(withMediaType: .video)
        let alphaDesc = try require(try await require(alphaTracks.first, "alpha video track").load(.formatDescriptions).first, "alpha format desc")
        expectEqual(CMFormatDescriptionGetMediaSubType(alphaDesc), kCMVideoCodecType_HEVC, "MOV alpha track uses HEVC")
        let hasAlpha = CMFormatDescriptionGetExtension(alphaDesc, extensionKey: kCMFormatDescriptionExtension_ContainsAlphaChannel) as? Bool
        expectEqual(hasAlpha, true, "MOV alpha track carries alpha channel")
    }

    await test("Writer: detachedCopy preserves both planes of a planar 420v CVPixelBuffer independently") {
        var made: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &made)
        expectEqual(status, kCVReturnSuccess, "planar 420v pixel buffer created")
        let source = try require(made, "planar source")
        expect(CVPixelBufferIsPlanar(source), "source is planar")
        expectEqual(CVPixelBufferGetPlaneCount(source), 2, "two planes (Y and CbCr)")

        CVPixelBufferLockBaseAddress(source, [])
        for plane in 0..<2 {
            let fill: Int32 = plane == 0 ? 0x5A : 0xA5
            if let base = CVPixelBufferGetBaseAddressOfPlane(source, plane) {
                memset(base, fill, CVPixelBufferGetBytesPerRowOfPlane(source, plane) * CVPixelBufferGetHeightOfPlane(source, plane))
            }
        }
        CVPixelBufferUnlockBaseAddress(source, [])

        let desc = try CMVideoFormatDescription(imageBuffer: source)
        let timing = CMSampleTimingInfo(duration: time(0.1), presentationTimeStamp: time(2), decodeTimeStamp: .invalid)
        let sample = try CMSampleBuffer(imageBuffer: source, formatDescription: desc, sampleTiming: timing)
        let copied = try require(MovieWriter.detachedCopy(of: sample), "detached planar copy")
        let copyPixels = try require(copied.imageBuffer, "copy pixel buffer")
        expect(copyPixels !== source, "copy owns a separate CVPixelBuffer")
        expect(CVPixelBufferIsPlanar(copyPixels), "copy is planar")
        expectEqual(CVPixelBufferGetPlaneCount(copyPixels), 2, "copy has two planes")

        // Wipe the source buffer after copying to confirm the copy does not alias source memory
        CVPixelBufferLockBaseAddress(source, [])
        for plane in 0..<2 {
            if let base = CVPixelBufferGetBaseAddressOfPlane(source, plane) {
                memset(base, 0x00, CVPixelBufferGetBytesPerRowOfPlane(source, plane) * CVPixelBufferGetHeightOfPlane(source, plane))
            }
        }
        CVPixelBufferUnlockBaseAddress(source, [])

        CVPixelBufferLockBaseAddress(copyPixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(copyPixels, .readOnly) }
        for plane in 0..<2 {
            let expected: UInt8 = plane == 0 ? 0x5A : 0xA5
            let base = try require(CVPixelBufferGetBaseAddressOfPlane(copyPixels, plane), "plane \(plane) base")
            let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(copyPixels, plane)
            let height = CVPixelBufferGetHeightOfPlane(copyPixels, plane)
            let widthBytes = CVPixelBufferGetWidthOfPlane(copyPixels, plane) * (plane == 0 ? 1 : 2)
            var mismatch = false
            for row in 0..<height {
                let ptr = (base + row * bytesPerRow).assumingMemoryBound(to: UInt8.self)
                for col in 0..<widthBytes where ptr[col] != expected { mismatch = true; break }
                if mismatch { break }
            }
            expect(!mismatch, "plane \(plane) bytes match 0x\(String(expected, radix: 16)) independently of source")
        }
    }

    await test("Writer: finish() logs and reports AVAudioFile.write failure during audio-only trailing padding") {
        let run = try TestRecording(folder: "writer-finish-pad-error", audioOnly: true, microphone: false, settings: ["recordWinSound": true, "audioFormat": "alac"], tap: true)
        let writer = run.writer
        try writer.prepareAudio()
        writer.startCapturing()
        // Write 0.5 s of tap audio and 1.5 s of backup audio so finish() must pad the tap's AVAudioFile from 0.5 s to 1.5 s
        for index in 0..<15 {
            let t = Double(index) * 0.1
            if index < 5 {
                let tap = try audioBuffer(rate: 48000, channels: 2, frames: 4800, at: run.at(t), amplitude: 0.2)
                writer.write(CaptureSample(kind: .audio, buffer: tap, pts: run.at(t), arrival: run.at(t + 0.1)))
            }
            let bkp = try audioBuffer(rate: 48000, channels: 2, frames: 4800, at: run.at(t), amplitude: 0.2)
            writer.write(CaptureSample(kind: .backupAudio, buffer: bkp, pts: run.at(t), arrival: run.at(t + 0.1)))
        }
        // Close the underlying system AVAudioFile before finish() so trailing silence padding throws a real write error
        let systemOpt = Mirror(reflecting: writer).children.first { $0.label == "system" }?.value
        let systemTrack = systemOpt.flatMap { Mirror(reflecting: $0).children.first { $0.label == "some" }?.value }
        let systemFile = systemTrack.flatMap { track in
            Mirror(reflecting: track).children.first { $0.label == "file" }?.value as? AVAudioFile
        }
        try require(systemFile, "system audio file").close()

        RecLog.lines = []
        let finished = writer.finish()
        expect(finished.sessionStarted, "session had started")
        expect(finished.finishError != nil, "finishError recorded when trailing padding write fails")
        expect(RecLog.lines.contains { $0.contains("trailing padding could not be written") }, "padding error logged: \(RecLog.lines)")
        expect(run.failures.isEmpty, "fail() is not fired again after isCapturing becomes false")
    }
}
