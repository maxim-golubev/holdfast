//
//  RecordingSaver.swift
//  Holdfast
//

import AppKit
import AVFoundation
import Darwin
import LAME
import SwiftUI

/// What is done with a recording once its capture has stopped and its inputs are finished: closing the file, the
/// audio mix or MP3 conversion, and telling the user where it is. `RecordingSession` awaits `save` in its
/// `finalizing` state.
@MainActor
enum RecordingSaver {
    /// What follows once the inputs are finished (`taken`): the file is closed, then it is post-processed (audio
    /// mix, MP3 conversion); it returns when the files are final, and only then is the session idle. Nothing here
    /// blocks the main thread. It works from `recording` and what the writer handed over, not from settings.
    static func save(_ session: RecordingSession, recording: RecordingContext, taken: MovieWriter.Finished, earlyReason: String?, cancelled: Bool) async {
        let frame = taken.frame
        // Nil when nothing arrived: the writer has removed its empty file or package, and the report below says so
        let writer = taken.writer
        // A writer that already failed has nothing to finish
        var closed = false
        var closeError: Error?
        if let writer = writer, writer.status == .writing {
            do {
                try await RecordingMixer.finishWriting(writer)
                closed = writer.status == .completed
            } catch {
                closeError = error
                closed = false
            }
        }
        let failureTitle = earlyReason == nil ? "Failed to Save File" : "Recording Stopped Early"
        // Not "Stopped Early", which says that what came before the stop was saved
        let nothingTitle = "Recording Not Saved"
        var removeSpans = true
        if !session.filesDeleted && taken.sessionStarted {
            // Log call tap summary before `present` writes "Recording saved:"
            logCallSpans(recording.callSpansURL)
        }
        if session.filesDeleted {
            // The reason says it all: what was written is gone with its name, and there is no file to point to
            report("Recording Stopped Early", of: recording, earlyReason ?? "")
        } else if !taken.sessionStarted && cancelled {
            // Stopped before the first frame or the first audio arrived. Nothing was lost, so nothing is reported as
            // failed, and the user who stopped it needs no notification to know.
            RecLog.write("Recording cancelled: it was stopped before anything was recorded")
        } else if !taken.sessionStarted {
            // Stopped, early or by the user, before the first frame (or the first system audio of an audio-only recording)
            let nothing = recording.audioOnly ? "No audio arrived, so nothing was recorded and no file was kept." : "Nothing was recorded, so no file was kept."
            report(nothingTitle, of: recording, (earlyReason.map { $0 + " " } ?? "") + nothing)
        } else if !recording.audioOnly {
            if !closed {
                RecLog.write("The video file could not be closed: writer status \(String(describing: writer?.status.rawValue)), error \(String(describing: closeError ?? writer?.error))")
                var body = earlyReason ?? ""
                if let error = closeError?.localizedDescription ?? writer?.error?.localizedDescription, !body.contains(error) { body += (body.isEmpty ? "" : " ") + error }
                if body.isEmpty { body = "Unknown error." }
                if FileManager.default.fileExists(atPath: recording.rawURL.path) {
                    // The file is written in fragments, so it plays up to the last few seconds without having been closed.
                    // It leaves its temporary name; no mix is attempted on it.
                    let kept = recording.unmixedURL.map { RecordingFileStore.keep(written: recording.rawURL, as: $0) } ?? recording.rawURL
                    body += " " + String(format: "The file could not be closed. What was written before that was kept as: %@", kept.path)
                } else {
                    body += " " + movedNote(for: recording.rawURL)
                }
                report(failureTitle, of: recording, body)
            } else {
                if recording.mixesAudio {
                    // Where the recording ends up is only known after the mix
                    await mix(session, recording: recording, frame: frame, earlyReason: earlyReason)
                } else {
                    present(recording.finalURL, image: frame, recording: recording, earlyReason: earlyReason)
                }
            }
        } else {
            if recording.recordMic, let writer = writer, !closed {
                // The microphone file did not close: the package is kept as it is and is not merged or mixed.
                // Spans are kept since `mergeSystemAudio` was skipped.
                removeSpans = false
                let (kept, _) = keepClosed(written: recording.rawURL, target: recording.closedURL, base: recording.base)
                var body = earlyReason ?? ""
                if let error = closeError?.localizedDescription ?? writer.error?.localizedDescription, !body.contains(error) { body += (body.isEmpty ? "" : " ") + error }
                body += (body.isEmpty ? "" : " ") + keptNote(kept, "The microphone file could not be closed. The recording was kept with separate audio files: %@")
                report(failureTitle, of: recording, body)
            } else {
                // Merge system audio while still under the temporary `.recording.` path so a kill mid-merge leaves
                // leftovers that launch recovery finds and finishes.
                await mergeSystemAudio(recording, at: recording.rawURL)
                let (kept, renameNote) = keepClosed(written: recording.rawURL, target: recording.closedURL, base: recording.base)
                if recording.micAudioURL == nil, let written = recording.backupAudioURL, let closedBackup = recording.backupClosedURL,
                   FileManager.default.fileExists(atPath: written.path) {
                    _ = keepClosed(written: written, target: closedBackup, base: recording.base + RecordingFileStore.backupSuffix)
                }
                if recording.micAudioURL == nil, let written = recording.callAudioURL, let closedCall = recording.callClosedURL,
                   FileManager.default.fileExists(atPath: written.path) {
                    _ = keepClosed(written: written, target: closedCall, base: recording.base + RecordingFileStore.callSuffix)
                }
                if let renameNote { RecLog.write(renameNote) }
                await finishAudioRecording(recording, at: kept, earlyReason: earlyReason, note: renameNote)
            }
        }
        // The final files are written: the taps' spans have served
        if removeSpans {
            RecordingFileStore.removeTapSpans(recording.tapSpansURL)
            RecordingFileStore.removeTapSpans(recording.callSpansURL)
        }
    }

    /// Renames a finished audio-only recording off its `.recording.` temporary name to `target`, falling back to a
    /// numbered free name if `target` is already taken. Returns the resulting URL and an optional note if renaming
    /// failed completely.
    private static func keepClosed(written: URL, target: URL?, base: String) -> (url: URL, note: String?) {
        guard let target else { return (written, nil) }
        let kept = RecordingFileStore.keep(written: written, as: target)
        if kept == target { return (kept, nil) }
        guard FileManager.default.fileExists(atPath: written.path) else { return (written, nil) }
        let fallback = RecordingFileStore.freeURL(base: base, label: nil, ending: target.pathExtension)
        if fallback != target {
            let moved = RecordingFileStore.keep(written: written, as: fallback)
            if moved == fallback { return (moved, nil) }
        }
        return (written, String(format: "The recording could not be renamed from its temporary name and is still at: %@", written.path))
    }

    /// What the call tap recorded, for the log, from the spans the writer kept of it: how long it delivered. A
    /// recording without a call has none.
    private static func logCallSpans(_ url: URL?) {
        guard let url, let spans = TapSpans.read(url) else { return }
        guard let last = spans.spans.last else {
            RecLog.write("Call audio: the call tap delivered nothing in this recording (no call played)")
            return
        }
        let end = last.end.isFinite ? last.end : last.start
        RecLog.write(String(format: "Call audio: the call tap delivered for %.1f s in %d %@, between %.1f s and %.1f s of the recording",
                            spans.aliveSeconds(upTo: end), spans.spans.count, spans.spans.count == 1 ? "stretch" : "stretches", spans.spans[0].start, end))
    }

    /// Reports a failure of `recording` (`UserNotice.reportFailure`). While another recording is starting or running,
    /// the report says first which recording it is about (`RecorderController.failureMessage`).
    private static func report(_ title: String, of recording: RecordingContext, _ message: String) {
        UserNotice.reportFailure(title: title, message: RecorderController.shared.failureMessage(message, about: recording))
    }

    /// Mixes the audio tracks of a finished video recording and presents the result. Returns when the recording has
    /// its final name. The recording as it was written is only removed or renamed after the mix has been written
    /// completely, checked against it and moved to the final name; whatever goes wrong before that, it is kept
    /// under its "(unmixed, N audio tracks)" name and the user is told. The work itself runs off the main thread.
    /// With the process tap the system audio of the mix comes stretch by stretch from the tap or its backup, by the
    /// tap's spans written while recording (`RecordingFiles.tapSpansURL`).
    private static func mix(_ session: RecordingSession, recording: RecordingContext, frame: NSImage?, earlyReason: String?) async {
        guard let mixURL = recording.mixURL, let unmixedURL = recording.unmixedURL else { return }
        let raw = recording.rawURL
        let final = recording.finalURL
        let early = earlyReason.map { $0 + " " } ?? ""
        var failure: String?
        var ownsMixFile = false
        // The mix writes a second file of about the same size next to the recording. On a nearly full disk the
        // recording is kept as it is rather than put at risk.
        if !RecordingFileStore.hasRoomForCopy(of: raw) {
            failure = DiskSpace.noRoom(to: "mix the audio tracks")
        } else {
            do {
                // Check before creating anything so a pre-existing file at `mixURL` is never deleted on failure
                try RecordingFileStore.checkFree(staging: mixURL)
                ownsMixFile = true
                session.mixProgressed(0)
                let settings = recording.audioSettings
                let spans = recording.tapSpansURL.flatMap { TapSpans.read($0) }
                let plan = try await RecordingMixer.mix(source: raw, output: mixURL, fileType: recording.fileType, audioSettings: settings,
                                                        tapSpans: spans, separateMicrophone: recording.separatesMicrophone,
                                                        levelVoices: recording.levelVoices) { fraction in
                    DispatchQueue.main.async { session.mixProgressed(fraction) }
                }
                try await RecordingMixer.verify(source: raw, output: mixURL, plan: plan)
                // A rename within the folder: the final name appears with the complete file or not at all
                try FileManager.default.moveItem(at: mixURL, to: final)
            } catch {
                print("Failed to mix the audio tracks: \(error)")
                failure = error.localizedDescription
            }
        }
        if let failure = failure {
            // What the mix wrote is incomplete or not to be trusted, and the recording has everything
            if ownsMixFile { try? FileManager.default.removeItem(at: mixURL) }
            let kept = RecordingFileStore.keep(written: raw, as: unmixedURL)
            guard FileManager.default.fileExists(atPath: kept.path) else {
                // Not a place to claim the recording is: the writer kept writing through its open file, wherever that went
                report("Audio Mix Failed", of: recording, early + String(format: "Mixing the audio failed: %@", failure) + " " + movedNote(for: raw))
                return
            }
            let tracks = recording.systemAudioBackup ? "with each audio track as it was recorded (\(RecoveryNames.tapTracks(call: true, microphone: recording.recordMic)))" : "with system audio and microphone as two separate audio tracks"
            let body = early + String(format: "Mixing the audio failed: %@ Nothing is lost: the recording is kept %@ in: %@", failure, tracks, kept.path)
            report("Audio Mix Failed", of: recording, body)
            if recording.showPreview { showPreview(url: kept, image: frame) }
            return
        }
        print("Mixed recording saved to \(final.path)")
        var leftover: URL?
        if recording.keepUnmixed {
            let kept = RecordingFileStore.keep(written: raw, as: unmixedURL)
            if kept != unmixedURL { leftover = kept }
        } else {
            do {
                try FileManager.default.removeItem(at: raw)
            } catch {
                print("Failed to remove the unmixed recording: \(error.localizedDescription)")
                leftover = RecordingFileStore.keep(written: raw, as: unmixedURL)
            }
        }
        // Said in the one notification of the saved recording, when there is one, and in the log
        let note = leftover.map { String(format: "Its unmixed copy could not be renamed or removed and is still at: %@", $0.path) }
        if let note { RecLog.write(note) }
        present(final, image: frame, recording: recording, earlyReason: earlyReason, note: note)
    }

    /// The system audio of a sound-only recording made with the process tap, which has two files once it is closed
    /// (`kept`: the file, or the package): the tap's and the backup's. They are merged into one, stretch by stretch
    /// from the source the tap's spans and the sound say (`RecordingMixer.mergeSystemAudio`), written under a
    /// staging name and checked, and only then does it take the tap's file's name; the two files are kept beside it
    /// with "Keep the Unmixed Recording" (in the package `sys-tap` and `sys-backup`, else "(system audio tap)" and
    /// "(system audio backup)"), deleted otherwise. A merge that fails leaves the files as they are, the tap's as
    /// the recording's system audio, and is reported.
    private static func mergeSystemAudio(_ recording: RecordingContext, at location: URL) async {
        guard recording.systemAudioBackup, let written = recording.systemAudioURL, let backupClosed = recording.backupClosedURL,
              let tapKept = recording.tapKeptURL else { return }
        let inPackage = recording.micAudioURL != nil
        // Operate at `location` (still `.recording.`) so a kill mid-merge stays visible to launch recovery
        let tap = inPackage ? location.appendingPathComponent(written.lastPathComponent) : location
        let backup = inPackage ? location.appendingPathComponent(backupClosed.lastPathComponent)
            : (recording.backupAudioURL.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } ?? backupClosed)
        let keptTap = inPackage ? location.appendingPathComponent(tapKept.lastPathComponent) : tapKept
        // The call tap's file, when there is one
        var call: URL?
        if let callClosed = recording.callClosedURL {
            let found = inPackage ? location.appendingPathComponent(callClosed.lastPathComponent)
                : (recording.callAudioURL.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } ?? callClosed)
            if FileManager.default.fileExists(atPath: found.path) { call = found }
        }
        guard FileManager.default.fileExists(atPath: tap.path), FileManager.default.fileExists(atPath: backup.path) else {
            RecLog.write("System audio: the tap's or the backup's file is missing, nothing to merge")
            return
        }
        let staged = inPackage ? RecordingFileStore.stagingURL(for: tap) : RecordingFileStore.stagingURL(for: recording.closedURL ?? tap)
        let spans = recording.tapSpansURL.flatMap { TapSpans.read($0) }
        let settings = recording.audioSettings
        let notMerged = "The system audio from the process tap and from its backup could not be merged: %@ The recording keeps the system audio of the process tap; what screen capture recorded as its backup is next to it: %@"
        // Before anything is written, and apart from what follows: a file in the way is not this merge's to remove
        do {
            try RecordingFileStore.checkFree(staging: staged)
        } catch {
            report("System Audio Not Merged", of: recording, String(format: notMerged, error.localizedDescription, backup.path))
            return
        }
        do {
            guard RecordingFileStore.hasRoomForCopy(of: tap) else { throw RecordingError(DiskSpace.noRoom(to: "merge the system audio")) }
            let mergeSettings = SettingsBox(settings)
            let callURL = call
            try await RecordingMixer.runWithWatchdog(stallMessage: String(format: "Merging system audio made no progress for %d seconds and was given up.", Int(RecordingMixer.stallLimit))) { watchdog in
                _ = try RecordingMixer.mergeSystemAudio(tap: tap, backup: backup, call: callURL, spans: spans, to: staged, settings: mergeSettings.value, watchdog: watchdog)
            }
            try RecordingFileStore.adoptMergedSystemAudio(merged: staged, tap: tap, keptTap: keptTap, backup: backup, call: call, keepSources: recording.keepUnmixed)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            report("System Audio Not Merged", of: recording, String(format: notMerged, error.localizedDescription, backup.path))
        }
    }

    private struct SettingsBox: @unchecked Sendable {
        let value: [String: Any]
        init(_ value: [String: Any]) { self.value = value }
    }

    /// What follows an audio-only recording once its files are closed and `file` (the audio file or the package) has
    /// left its temporary name: MP3 conversion, the mix of a .qma package, or just the report. Returns when the files
    /// are in their final state. A conversion or mix that fails leaves no partial file and is reported with where the
    /// recording is.
    private static func finishAudioRecording(_ recording: RecordingContext, at file: URL, earlyReason: String?, note: String? = nil) async {
        let early = earlyReason.map { $0 + " " } ?? ""
        let audioIcon = NSImage(named: "audioIcon")
        if recording.audioFormat == .mp3 && !recording.recordMic {
            do {
                try await convertToMP3(file, to: recording.finalURL, bitrate: recording.audioQuality)
                // Only now that the MP3 is known to be complete
                try? FileManager.default.removeItem(at: file)
                present(recording.finalURL, image: audioIcon, recording: recording, earlyReason: earlyReason)
            } catch {
                let reason = String(format: "Converting to MP3 failed: %@", error.localizedDescription)
                report("MP3 Conversion Failed", of: recording, early + reason + " " + keptNote(file, "Nothing is lost: the recording is kept as: %@"))
            }
        } else if recording.remuxAudio && recording.recordMic {
            do {
                let info = try QmaInfo.read(package: file)
                // With the settings the recording was started with, not the current ones
                try await mixPackage(file, info: info, to: recording.finalURL, saveAsMP3: info.exportMP3, audioQuality: recording.audioQuality,
                                     levelVoices: recording.levelVoices)
                present(recording.finalURL, image: audioIcon, recording: recording, earlyReason: earlyReason, note: note)
            } catch {
                let body = early + String(format: "Mixing the audio failed: %@", error.localizedDescription) + " " + keptNote(file, "Nothing is lost: the recording is kept with separate audio files in: %@")
                report("Audio Mix Failed", of: recording, body)
            }
        } else {
            // A package when there is a microphone, a single audio file otherwise
            let icon = recording.recordMic ? NSImage(named: "qmaIcon") : audioIcon
            present(file, image: icon, recording: recording, earlyReason: earlyReason, note: note)
        }
    }

    /// Tells the user where the finished recording is: why it ended early if it did, then its preview, or else one
    /// quiet notification when the "Notifications" setting includes finished recordings (with `note` after the
    /// path), then the trimmer of a video when it opens after every recording. A file that is not there is reported
    /// instead: the writer kept writing through its open file wherever the save folder went.
    private static func present(_ url: URL, image: NSImage?, recording: RecordingContext, earlyReason: String?, note: String? = nil) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            let reason = earlyReason.map { $0 + " " } ?? ""
            report(earlyReason == nil ? "Recording Not Found" : "Recording Stopped Early", of: recording, reason + movedNote(for: url))
            return
        }
        RecLog.write("Recording saved: \(url.path)")
        if let reason = earlyReason {
            let body = reason + " " + String(format: "The recording up to that point is saved as: %@", url.path) + (note.map { " " + $0 } ?? "")
            report("Recording Stopped Early", of: recording, body)
        }
        if recording.showPreview, let image {
            showPreview(url: url, image: image)
            if let note, earlyReason == nil {
                let body = String(format: "File saved to: %@", url.path) + " " + note
                UserNotice.showNotification(.finished, title: "Recording Completed", body: body, id: "holdfast.completed.\(UUID().uuidString)")
            }
        } else if earlyReason == nil {
            // After an early stop the report above has said where the recording is
            let body = String(format: "File saved to: %@", url.path) + (note.map { " " + $0 } ?? "")
            UserNotice.showNotification(.finished, title: "Recording Completed", body: body, id: "holdfast.completed.\(UUID().uuidString)")
        }
        if recording.trimAfterRecord && !recording.audioOnly {
            AppDelegate.shared.openTrimmer(url)
        }
    }

    /// What to tell the user when a recording is not where it was written to: the save folder was renamed or moved
    /// (or its volume went away) while recording. The file still has the name it was written under.
    private static func movedNote(for written: URL) -> String {
        return String(format: "The recording is no longer at %@: the folder was moved or renamed, or its disk was removed, while recording. Look for the file \"%@\" where the folder is now; it holds everything that was recorded.", written.deletingLastPathComponent().path, written.lastPathComponent)
    }

    /// `sentence` (a format with the path) when the recording is at `url`, where it was written; where to look for it
    /// when it is not.
    private static func keptNote(_ url: URL, _ sentence: String) -> String {
        return FileManager.default.fileExists(atPath: url.path) ? String(format: sentence, url.path) : movedNote(for: url)
    }

    /// Shows the floating preview for a finished recording, in place of the one before. `image` is that recording's
    /// first frame or an icon. Each preview has a window of its own: what an earlier one has scheduled (closing
    /// itself after a few seconds) must not reach a later one.
    static func showPreview(url: URL, image: NSImage?) {
        guard let previewImage = image, let screen = ScreenContent.getScreenWithMouse() else { return }
        for window in NSApp.windows(.preview) { window.close() }
        // As large as the view asks for (the picture, the file name, where it was saved and Done), at the bottom right
        let content = FirstClickHostingView(rootView: PreviewView(frame: previewImage, fileURL: url))
        let fitting = content.fittingSize
        let size = fitting.width > 0 && fitting.height > 0 ? fitting : NSSize(width: 272, height: 210)
        let area = screen.visibleFrame
        let window = PreviewWindow(contentRect: NSRect(x: area.maxX - size.width - 14, y: area.minY + 14, width: size.width, height: size.height),
                                   styleMask: [.nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: false)
        window.identifier = .preview
        window.level = .statusBar
        // Where the user is when the recording ends, a full-screen meeting included
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        window.contentView = content
        window.orderFrontRegardless()
    }

    /// Mixes the two files of the .qma `package`, at the volumes its `info` gives, into `output`: an audio file of the
    /// package's encoder (`QmaInfo.mixEnding`), or an MP3 when `saveAsMP3`; `output` has that extension. Everything is written under staging
    /// names first (`RecordingFileStore.stagingURL`), and `output` appears only with the complete, checked file;
    /// otherwise this throws and leaves nothing. A file at `output` is replaced only when `replacing` (a name confirmed
    /// in the save panel). `audioQuality` is the bitrate of lossy formats in kbit/s. With `levelVoices` each of the two
    /// files gets its "Level Voices" gain besides its volume, and the mix goes through the limiter
    /// (`RecordingMixer.mixPackage`). The package is only read.
    nonisolated static func mixPackage(_ package: URL, info: QmaInfo, to output: URL, saveAsMP3: Bool, replacing: Bool = false, audioQuality: Int,
                                       levelVoices: Bool) async throws {
        let ending = saveAsMP3 ? "mp3" : info.mixEnding
        guard output.pathExtension.lowercased() == ending else {
            throw RecordingError(String(format: "The name of the mixed file must end in .%@.", ending))
        }
        // The mix is about as large as one of the two files, and an MP3 is made from it next to it
        guard RecordingFileStore.hasRoomForCopy(of: package, in: output.deletingLastPathComponent()) else {
            throw RecordingError(DiskSpace.noRoom(to: "mix the audio tracks"))
        }
        let mixed = RecordingFileStore.stagingURL(for: output, ending: info.mixEnding)
        try RecordingFileStore.checkFree(staging: mixed)
        let settings = MovieWriter.audioSettings(format: info.encoder, quality: audioQuality, videoFormat: nil)
        do {
            try await RecordingMixer.mixPackage(system: info.systemAudio(in: package), microphone: info.microphone(in: package),
                                                volumes: (info.sysVol, info.micVol), levelVoices: levelVoices, to: mixed, settings: settings)
            if saveAsMP3 {
                try await convertToMP3(mixed, to: output, bitrate: audioQuality, replacing: replacing)
                try? FileManager.default.removeItem(at: mixed)
            } else {
                try RecordingFileStore.publish(mixed, as: output, replacing: replacing)
            }
        } catch {
            try? FileManager.default.removeItem(at: mixed)
            throw error
        }
    }

    /// Converts the audio file `source` to MP3 at `bitrate` kbit/s into `output`. The MP3 is written under its
    /// staging name (`RecordingFileStore.stagingURL`) and gets `output` only once it opens and is as long as
    /// `source`; otherwise this throws and leaves nothing. A file at `output` is replaced only when `replacing` (a
    /// name confirmed in the save panel). `source` is only read.
    nonisolated static func convertToMP3(_ source: URL, to output: URL, bitrate: Int, replacing: Bool = false) async throws {
        guard RecordingFileStore.hasRoomForCopy(of: source, in: output.deletingLastPathComponent()) else {
            throw RecordingError(DiskSpace.noRoom(to: "convert the recording to MP3"))
        }
        let staged = RecordingFileStore.stagingURL(for: output)
        try RecordingFileStore.checkFree(staging: staged)
        do {
            try await RecordingMixer.runWithWatchdog(stallMessage: String(format: "Converting to MP3 made no progress for %d seconds and was given up.", Int(RecordingMixer.stallLimit))) { watchdog in
                try encodeToMP3(source: source, destination: staged, bitrate: bitrate, watchdog: watchdog)
                try RecordingMixer.verifyConversion(source: source, output: staged)
            }
            try RecordingFileStore.publish(staged, as: output, replacing: replacing)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
    }

    /// Encodes `source` to MP3 at `bitrate` kbit/s into `destination` via LAME directly. Breaks cleanly on EOF
    /// (`frameLength == 0`), always flushes LAME's tail, validates every LAME return code and every POSIX `write`,
    /// and updates `watchdog` on every chunk.
    private nonisolated static func encodeToMP3(source: URL, destination: URL, bitrate: Int, watchdog: RecordingMixer.StallWatchdog) throws {
        let sourceFile = try AVAudioFile(forReading: source)
        let format = sourceFile.processingFormat
        let channels = Int(format.channelCount)
        guard channels == 1 || channels == 2, format.sampleRate > 0 else {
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
        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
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
            if watchdog.didStall {
                throw RecordingError(String(format: "Converting to MP3 made no progress for %d seconds and was given up.", Int(RecordingMixer.stallLimit)))
            }
            let remaining = sourceFile.length - sourceFile.framePosition
            let toRead = AVAudioFrameCount(min(AVAudioFramePosition(frameCount), remaining))
            guard toRead > 0 else { break }
            pcmBuffer.frameLength = 0
            do {
                try sourceFile.read(into: pcmBuffer, frameCount: toRead)
            } catch {
                // Compressed decoders (AAC/Opus/FLAC) can hit actual EOF slightly before `sourceFile.length`,
                // throwing `nilError` from `AVAudioFile.read`; treat EOF cleanly once audio has been decoded.
                if sourceFile.framePosition > 0 && pcmBuffer.frameLength == 0 { break }
                throw error
            }
            let readFrames = pcmBuffer.frameLength
            if readFrames == 0 { break }

            let encoded: Int32 = try mp3Buffer.withUnsafeMutableBufferPointer { out in
                guard let outBase = out.baseAddress else {
                    throw RecordingError("Could not access the MP3 output buffer.")
                }
                let nsamples = Int32(readFrames)
                let outSize = Int32(out.count)
                if let floatData = pcmBuffer.floatChannelData {
                    if format.isInterleaved && channels == 2 {
                        return lame_encode_buffer_interleaved_ieee_float(lame, floatData[0], nsamples, outBase, outSize)
                    } else {
                        let left = floatData[0]
                        let right = channels >= 2 ? floatData[1] : floatData[0]
                        return lame_encode_buffer_ieee_float(lame, left, right, nsamples, outBase, outSize)
                    }
                } else if let int16Data = pcmBuffer.int16ChannelData {
                    if format.isInterleaved && channels == 2 {
                        return lame_encode_buffer_interleaved(lame, int16Data[0], nsamples, outBase, outSize)
                    } else {
                        let left = int16Data[0]
                        let right = channels >= 2 ? int16Data[1] : int16Data[0]
                        return lame_encode_buffer(lame, left, right, nsamples, outBase, outSize)
                    }
                } else if let int32Data = pcmBuffer.int32ChannelData {
                    if format.isInterleaved && channels == 2 {
                        return lame_encode_buffer_interleaved_int(lame, int32Data[0], nsamples, outBase, outSize)
                    } else {
                        let left = int32Data[0]
                        let right = channels >= 2 ? int32Data[1] : int32Data[0]
                        return lame_encode_buffer_int(lame, left, right, nsamples, outBase, outSize)
                    }
                } else {
                    throw RecordingError("Unsupported PCM buffer format for MP3 conversion.")
                }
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
            watchdog.noteProgress()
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
}
