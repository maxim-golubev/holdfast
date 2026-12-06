//
//  RecordingRecovery.swift
//  Holdfast
//

import AppKit
import AVFoundation
import Foundation

/// What is done at launch about the recordings an earlier run left under a temporary name. `RecorderController`
/// has one. It is not part of the recording state: a recording can be started while it runs, since it only works
/// on files of an earlier run. Quitting waits for it.
@MainActor
final class RecordingRecovery {
    /// Whether leftovers of an earlier run are still being dealt with
    private(set) var isRunning = false
    /// From 0 to 1 while a recording left by an earlier run is being mixed, nil otherwise
    private(set) var progress: Double?
    private var handlers = [() -> Void]()
    /// It began or ended
    var runningChanged: @MainActor () -> Void = {}
    var progressChanged: @MainActor () -> Void = {}
    /// Title and text of the one report of what was found
    var report: @MainActor (String, String) -> Void = { _, _ in }

    /// Runs `handler` once the recovery is over; at once when it is not running.
    func whenDone(_ handler: @escaping () -> Void) {
        if isRunning { handlers.append(handler) } else { handler() }
    }

    /// A folder that holds leftovers of an earlier run, and what they are
    struct Folder {
        let path: String
        let leftovers: [RecordingFileStore.Leftover]
    }

    /// What a launch finds in the folders recordings were written to
    struct Search {
        /// The folders that hold leftovers, the save folder first
        var found = [Folder]()
        /// Remembered folders that need not be looked into again: gone, or without leftovers
        var forget = [String]()
        /// Orphaned `.tap-alive.txt`/`.call-alive.txt` files found during the same pass
        var orphanedSpans = [URL]()
    }

    /// Looks for leftovers in the save folder (`current`) and in the folders recordings were written to before
    /// (`remembered`, `AppSettings.recordingFolders`), each once. A folder that is gone or holds no leftovers is to be
    /// forgotten. One that cannot be read (not allowed, or on a volume that is not there now) is passed over without
    /// a word and stays remembered: nothing is known about what it holds.
    nonisolated static func search(current: String, remembered: [String]) -> Search {
        var search = Search()
        var seen = Set<String>()
        let known = Set(remembered.map(RecordingFolders.standard))
        // Each folder under the path it was given with, told apart by its standard one
        for folder in [current] + remembered {
            let path = RecordingFolders.standard(folder)
            guard !path.isEmpty, seen.insert(path).inserted else { continue }
            var st = stat()
            if stat(folder, &st) != 0 {
                let err = errno
                // Only forget when definitely gone (ENOENT/ENOTDIR), never on permission errors (EACCES/EPERM, e.g. TCC)
                if (err == ENOENT || err == ENOTDIR) && known.contains(path) && !RecordingFolders.volumeIsAway(path) {
                    search.forget.append(path)
                }
                continue
            }
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                // Replaced by a regular file
                if known.contains(path) { search.forget.append(path) }
                continue
            }
            guard let scanned = RecordingFileStore(directory: folder).scan() else { continue }
            search.orphanedSpans.append(contentsOf: scanned.orphanedSpans)
            if !scanned.leftovers.isEmpty {
                search.found.append(Folder(path: folder, leftovers: scanned.leftovers))
            } else if known.contains(path) {
                search.forget.append(path)
            }
        }
        return search
    }

    /// Once at launch. A recording that was being written or mixed when the app crashed or was killed
    /// is still under its temporary name in the folder it was written to: the save folder (`directory`), or one of
    /// those recorded to before (`remembered`). Each such file gets a name that says what it is, and a
    /// recording that opens gets the audio mix it did not get (`recover`). The user is told in one report.
    /// Nothing is deleted. With another instance of the app running, the files may be its recording, so nothing is
    /// touched. `forget` gets the remembered folders that hold no leftovers (any more), on the main thread: at once
    /// those found so, and after the recovery those it cleared.
    func start(in directory: String, remembered: [String] = [], forget: @escaping @MainActor ([String]) -> Void = { _ in }) {
        let instances = NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
        guard !isRunning, instances.count <= 1 else { return }
        let search = RecordingRecovery.search(current: directory, remembered: remembered)
        if !search.forget.isEmpty { forget(search.forget) }
        // Remove orphaned .tap-alive.txt / .call-alive.txt discovered during the single search scan
        for url in search.orphanedSpans { RecordingFileStore.removeTapSpans(url) }
        let folders = search.found
        let found = folders.flatMap(\.leftovers)
        guard !found.isEmpty else { return }
        // The settings such a recording was started with are not known any more, so the mix uses the current ones
        let settings = Dictionary(found.filter { !$0.isAudio }.map { ($0.ending.lowercased(), MovieWriter.audioSettings(videoFormat: $0.ending.lowercased())) }, uniquingKeysWith: { first, _ in first })
        let separateMicrophone = !AppSettings.remuxAudio
        let levelVoices = AppSettings.levelVoices
        let audioQuality = AppSettings.audioQuality.rawValue
        isRunning = true
        runningChanged()
        // A token of its own, like every recording's (`SleepAssertion`): a recording may run meanwhile
        let activity = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "Finishing a recording from an earlier run")
        Task.detached {
            let recovered = await RecordingRecovery.recover(folders: folders, audioSettings: settings, separateMicrophone: separateMicrophone, levelVoices: levelVoices, audioQuality: audioQuality) { fraction in
                DispatchQueue.main.async {
                    guard self.isRunning else { return }
                    self.progress = fraction
                    self.progressChanged()
                }
            }
            let message = recovered.message
            await MainActor.run {
                if !recovered.cleared.isEmpty { forget(recovered.cleared) }
                ProcessInfo.processInfo.endActivity(activity)
                self.isRunning = false
                self.progress = nil
                self.progressChanged()
                self.runningChanged()
                let handlers = self.handlers
                self.handlers = []
                self.report("Recording Recovered", message)
                handlers.forEach { $0() }
            }
        }
    }

    /// Deals with the leftovers of every folder, one folder after the other (`recover`), and returns the one report
    /// about all of them: for each folder where it is and a paragraph about each of its leftovers. `cleared` are
    /// the folders that hold no leftovers afterwards: one whose leftover could not be renamed is looked into again
    /// at the next launch.
    nonisolated static func recover(folders: [Folder], audioSettings: [String: [String: Any]], separateMicrophone: Bool = false,
                                    levelVoices: Bool = false, audioQuality: Int = AppSettings.audioQuality.rawValue,
                                    progress: @escaping (Double) -> Void) async -> (message: String, cleared: [String]) {
        var sections = [String]()
        var cleared = [String]()
        for folder in folders {
            let outcome = await recoverItems(folder.leftovers, audioSettings: audioSettings, separateMicrophone: separateMicrophone,
                                             levelVoices: levelVoices, audioQuality: audioQuality, progress: progress)
            // Single post-recovery scan per folder: cleans newly orphaned spans (respecting kept bases and unmerged backups)
            // and checks whether any leftovers remain.
            if let postScan = RecordingFileStore(directory: folder.path).scan(excluding: outcome.keptBases) {
                for url in postScan.orphanedSpans { RecordingFileStore.removeTapSpans(url) }
                if postScan.leftovers.isEmpty { cleared.append(RecordingFolders.standard(folder.path)) }
            }
            sections.append(String(format: "Found in %@ from an earlier run of Holdfast that did not end normally:", folder.path) + "\n\n" + outcome.lines.joined(separator: "\n\n"))
        }
        return (sections.joined(separator: "\n\n"), cleared)
    }

    /// Deals with every leftover and returns one paragraph about each for the report. What an interrupted mix or
    /// conversion wrote goes out of the way first: it says nothing about the recording it was made from (the mix of a
    /// recording that was never closed is written under the same marker), and it would be in the way of a new mix.
    /// `audioSettings` are those to mix a video of each ending with; `separateMicrophone` keeps the microphone of a
    /// recording made with the process tap as a track of its own ("Mix Microphone into the Main Track" off);
    /// `levelVoices` mixes with "Level Voices", as the setting is now.
    nonisolated static func recover(_ found: [RecordingFileStore.Leftover], audioSettings: [String: [String: Any]], separateMicrophone: Bool = false,
                                    levelVoices: Bool = false, audioQuality: Int = AppSettings.audioQuality.rawValue,
                                    progress: @escaping (Double) -> Void) async -> [String] {
        let outcome = await recoverItems(found, audioSettings: audioSettings, separateMicrophone: separateMicrophone,
                                         levelVoices: levelVoices, audioQuality: audioQuality, progress: progress)
        // Clean spans for the recovered bases once per folder, keeping any base whose merge/rename did not finish
        // or whose unmerged backup still sits on disk.
        let touchedBases = Set(found.map { RecordingFileStore.recordingBase(for: $0.base) })
        let folders = Set(found.map { $0.url.deletingLastPathComponent().path })
        let spanEndings = [".\(RecordingFileStore.tapSpansEnding)", ".\(RecordingFileStore.callSpansEnding)"]
        for folder in folders {
            for url in RecordingFileStore(directory: folder).orphanedSpans(excluding: outcome.keptBases) {
                guard let matched = spanEndings.first(where: { url.lastPathComponent.hasSuffix($0) }) else { continue }
                let base = RecordingFolders.standard(String(url.path.dropLast(matched.count)))
                if touchedBases.contains(base) {
                    RecordingFileStore.removeTapSpans(url)
                }
            }
        }
        return outcome.lines
    }

    /// Recovers each item in `found` and returns its report lines alongside standardized recording bases whose
    /// tap-span files must still be kept.
    private nonisolated static func recoverItems(_ found: [RecordingFileStore.Leftover], audioSettings: [String: [String: Any]], separateMicrophone: Bool,
                                                 levelVoices: Bool, audioQuality: Int, progress: @escaping (Double) -> Void) async -> (lines: [String], keptBases: Set<String>) {
        let normalizedSettings = Dictionary(audioSettings.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        var lines = [String]()
        var keptBases = Set<String>()
        for leftover in found where leftover.kind == .mix {
            lines.append(rename(leftover, RecoveryNames.incompleteMix, "\"%@\" is what an interrupted audio mix or MP3 conversion had written. The recording it was made from is kept separately; this file can be deleted."))
        }
        for leftover in found where leftover.kind != .mix {
            let recordingBase = RecordingFileStore.recordingBase(for: leftover.base)
            if leftover.isAudio {
                let result = await recoverAudioOutcome(leftover, audioQuality: audioQuality)
                lines.append(result.line)
                if result.keepSpans { keptBases.insert(recordingBase) }
            } else {
                lines.append(await recover(leftover, audioSettings: normalizedSettings[leftover.ending.lowercased()] ?? [:], separateMicrophone: separateMicrophone, levelVoices: levelVoices, progress: progress))
                if leftover.kind == .recording && FileManager.default.fileExists(atPath: leftover.url.path) {
                    keptBases.insert(recordingBase)
                }
            }
        }
        return (lines, keptBases)
    }

    /// Renames a leftover to `<base> (<label>).<ending>` (numbered when taken) and returns `line` with its new name
    /// in place of `%@`, saying so when it could not be renamed
    private nonisolated static func rename(_ leftover: RecordingFileStore.Leftover, _ label: String, _ line: String) -> String {
        let target = RecordingFileStore.freeURL(base: leftover.base, label: label, ending: leftover.ending)
        let now = RecordingFileStore.keep(written: leftover.url, as: target)
        RecLog.write("Leftover \(leftover.url.lastPathComponent) -> \(now.lastPathComponent)")
        let text = String(format: line, now.lastPathComponent)
        return now == target ? text : text + " " + "It could not be renamed."
    }

    /// What the report says of a recording that does not open, `%@` its name
    private nonisolated static let unopenable = "\"%@\" is a recording that was not finished and cannot be opened."

    /// What it says of one that opens but was not closed, `seconds` long, after its name
    private nonisolated static func unfinished(_ seconds: Double) -> String {
        return String(format: "is a recording that was not finished (%@); its last seconds may be missing.", length(seconds))
    }

    /// An audio-only recording that was never closed or was interrupted mid-merge: an audio file, or a .qma package.
    /// For `.qma` packages, any stale `sys.mixing.*` staging file is removed and unmerged `sys-backup.*`/`sys-call.*`
    /// files are merged into `sys.*` using `.tap-alive.txt` when present.
    private nonisolated static func recoverAudioOutcome(_ leftover: RecordingFileStore.Leftover, audioQuality: Int) async -> (line: String, keepSpans: Bool) {
        guard leftover.ending.lowercased() == RecordingFileStore.packageEnding else {
            guard let seconds = await RecordingMixer.inspect(leftover.url).seconds else {
                let line = rename(leftover, RecoveryNames.damaged, unopenable)
                return (line, FileManager.default.fileExists(atPath: leftover.url.path))
            }
            let line = rename(leftover, RecoveryNames.recovered, "\"%@\" " + unfinished(seconds).replacingOccurrences(of: "%", with: "%%"))
            return (line, FileManager.default.fileExists(atPath: leftover.url.path))
        }
        let isMidMerge = leftover.kind == .packageMidMerge
        // Clean up any incomplete `sys.mixing.*` left inside the package by an interrupted system-audio merge
        for staged in RecordingFileStore.packageStagingFiles(in: leftover.url) {
            try? FileManager.default.removeItem(at: staged)
        }
        guard let info = try? QmaInfo.read(package: leftover.url) else {
            if !isMidMerge {
                let line = rename(leftover, RecoveryNames.damaged, unopenable)
                return (line, FileManager.default.fileExists(atPath: leftover.url.path))
            }
            return (String(format: "\"%@\" had an incomplete system audio merge; its temporary file was cleaned up.", leftover.url.lastPathComponent), false)
        }
        // If unmerged tap backup/call files sit inside the package alongside tap spans (or interrupted merge), merge them now
        let sys = info.systemAudio(in: leftover.url)
        let backup = leftover.url.appendingPathComponent("\(RecordingFileStore.backupFileName).\(info.format)")
        let keptTap = leftover.url.appendingPathComponent("\(RecordingFileStore.tapFileName).\(info.format)")
        let callCandidate = leftover.url.appendingPathComponent("\(RecordingFileStore.callFileName).\(info.format)")
        let call = FileManager.default.fileExists(atPath: callCandidate.path) ? callCandidate : nil
        let spansURL = RecordingFileStore.tapSpansURL(base: leftover.base)
        let hasUnmergedBackup = FileManager.default.fileExists(atPath: sys.path)
            && FileManager.default.fileExists(atPath: backup.path)
            && !FileManager.default.fileExists(atPath: keptTap.path)
        var mergedSystemAudio = false
        var mergeFailure: String?
        var workerStillRunning = false
        if hasUnmergedBackup && (isMidMerge || FileManager.default.fileExists(atPath: spansURL.path)) {
            let spans = TapSpans.read(spansURL)
            let staged = RecordingFileStore.stagingURL(for: sys)
            let settings = MovieWriter.audioSettings(format: info.encoder, quality: audioQuality, videoFormat: nil)
            if !RecordingFileStore.hasRoomForCopy(of: sys) {
                mergeFailure = DiskSpace.noRoom(to: "merge the system audio")
            } else {
                do {
                    try RecordingFileStore.checkFree(staging: staged)
                    let settingsBox = RecordingMixer.SendableBox(settings)
                    try await RecordingMixer.runWithWatchdog(
                        stallMessage: String(format: "Merging system audio made no progress for %d seconds and was given up.", Int(RecordingMixer.stallLimit)),
                        onAbandonedExit: { try? FileManager.default.removeItem(at: staged) }
                    ) { watchdog in
                        _ = try RecordingMixer.mergeSystemAudio(tap: sys, backup: backup, call: call, spans: spans, to: staged, settings: settingsBox.value, watchdog: watchdog)
                    }
                    try RecordingFileStore.adoptMergedSystemAudio(merged: staged, tap: sys, keptTap: keptTap, backup: backup, call: call, keepSources: true)
                    mergedSystemAudio = true
                } catch {
                    if (error as? RecordingMixer.StallError)?.drained == false {
                        workerStillRunning = true
                    } else {
                        try? FileManager.default.removeItem(at: staged)
                    }
                    mergeFailure = error.localizedDescription
                    RecLog.write("Failed to merge system audio in leftover package \(leftover.url.lastPathComponent): \(error.localizedDescription)")
                }
            }
        }
        let stillHasUnmergedBackup = hasUnmergedBackup && !mergedSystemAudio
        if isMidMerge {
            if mergedSystemAudio {
                return (String(format: "\"%@\" had an interrupted system audio merge, which was finished now.", leftover.url.lastPathComponent), false)
            }
            if let mergeFailure {
                let line = String(format: "\"%@\" had an interrupted system audio merge, and merging its system audio failed: %@ Its backup (%@) is still unmerged inside the package.",
                                  leftover.url.lastPathComponent, mergeFailure, backup.lastPathComponent)
                return (line, true)
            }
            return (String(format: "\"%@\" had an interrupted system audio merge; its incomplete temporary file was cleaned up.", leftover.url.lastPathComponent), stillHasUnmergedBackup)
        }
        if workerStillRunning {
            let line = String(format: "\"%@\" is a recording that was not finished. Merging its system audio timed out, so it was left in place.", leftover.url.lastPathComponent)
            return (line, true)
        }
        let system = await RecordingMixer.inspect(sys).seconds != nil
        let microphone = await RecordingMixer.inspect(info.microphone(in: leftover.url)).seconds != nil
        guard system || microphone else {
            let line = rename(leftover, RecoveryNames.damaged, unopenable)
            return (line, stillHasUnmergedBackup || FileManager.default.fileExists(atPath: leftover.url.path))
        }
        var line = "\"%@\" " + "is a recording that was not finished, with system audio and microphone as separate files."
        if mergedSystemAudio {
            line += " " + "Its system audio was merged now."
        } else if let mergeFailure {
            line += " " + String(format: "Merging its system audio failed: %@ Its backup (%@) is still unmerged inside the package.",
                                 mergeFailure, backup.lastPathComponent).replacingOccurrences(of: "%", with: "%%")
        }
        if system && microphone {
            line += " " + "Open it in Holdfast to listen to it or to export a mix."
        } else {
            let (bad, good) = system ? ("mic", "sys") : ("sys", "mic")
            line += " " + String(format: "Its file %@ cannot be opened; %@ opens on its own (Show Package Contents in Finder).", "\(bad).\(info.format)", "\(good).\(info.format)").replacingOccurrences(of: "%", with: "%%")
        }
        let renamed = rename(leftover, RecoveryNames.recovered, line)
        return (renamed, stillHasUnmergedBackup || FileManager.default.fileExists(atPath: leftover.url.path))
    }

    /// A length as the report gives it: "1h 2m 3s"
    private nonisolated static func length(_ seconds: Double) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.unitsStyle = .abbreviated
        return formatter.string(from: seconds) ?? ""
    }

    /// Deals with one recording left under its temporary name and returns what to tell the user about it.
    /// A file that does not open becomes `X (damaged)`. One that opens is mixed under the rules of `RecordingSaver.mix`:
    /// the mix is written to `X.mixing`, checked, and only then renamed, and the recording itself is only ever renamed.
    /// - Closed before the app went away (it is not in fragments any more): it is complete. Mix `X`, recording
    ///   `X (unmixed, N audio tracks)`. Only the file itself says so; a `.mixing` file next to it does not, because
    ///   the recovery mix of an unclosed recording leaves one too when it is interrupted.
    /// - Never closed: it plays up to its last seconds. Mix `X (recovered)`, recording `X (recovered, unmixed, N audio tracks)`.
    /// - The mix fails: recording `X (unmixed, N audio tracks)` when complete, `X (recovered)` when not.
    /// A recording made with the process tap is mixed by the tap's spans it left next to it (`TapSpans`), like
    /// after a stop, with the call tap's audio where the tap was not the source.
    nonisolated static func recover(_ leftover: RecordingFileStore.Leftover, audioSettings: [String: Any], separateMicrophone: Bool = false,
                                    levelVoices: Bool = false, progress: @escaping (Double) -> Void) async -> String {
        let raw = leftover.url
        let base = leftover.base
        let ending = leftover.ending
        let info = await RecordingMixer.inspect(raw)
        guard let seconds = info.seconds else {
            return rename(leftover, RecoveryNames.damaged, unopenable)
        }
        let complete = !info.fragmented
        let what = complete
            ? String(format: "is a complete recording (%@) whose audio had not been mixed yet when the app went away.", length(seconds))
            : unfinished(seconds)
        let tracks = info.mixable ? max(2, info.audioTracks) : info.audioTracks
        let separate: String
        if tracks > 2 {
            separate = "It plays, with its \(tracks) audio tracks as they were recorded (\(RecoveryNames.tapTracks(call: info.hasCallAudio, microphone: info.hasMicrophone))); many players only play the first."
        } else if tracks == 2 {
            separate = "It plays, with system audio and microphone as two separate audio tracks (many players only play the first, which is system audio)."
        } else if tracks == 1 {
            separate = "It plays with its single audio track."
        } else {
            separate = "It plays without audio."
        }
        let mixURL = RecordingFileStore.temporaryURL(base: base, marker: RecordingFileStore.mixMarker, ending: ending)
        var finalURL: URL?
        var failure: String?
        if !info.mixable {
            failure = "It does not have one video and two to four audio tracks."
        } else if FileManager.default.fileExists(atPath: mixURL.path) {
            // What the interrupted mix wrote could not be moved away; it is not overwritten
            failure = "The file of the interrupted mix is in the way."
        } else if !RecordingFileStore.hasRoomForCopy(of: raw) {
            failure = DiskSpace.noRoom(to: "mix the audio tracks")
        } else {
            do {
                let spans = TapSpans.read(RecordingFileStore.tapSpansURL(base: base))
                let plan = try await RecordingMixer.mix(source: raw, output: mixURL, fileType: ending.lowercased() == "mov" ? .mov : .mp4, audioSettings: audioSettings,
                                                        tapSpans: spans, separateMicrophone: separateMicrophone, levelVoices: levelVoices, progress: progress)
                try await RecordingMixer.verify(source: raw, output: mixURL, unfinished: !complete, plan: plan,
                                                onAbandonedExit: { try? FileManager.default.removeItem(at: mixURL) })
                // Choose a free destination AFTER the mix completes so a collision during the mix never deletes it
                finalURL = try RecordingFileStore.publishFree(mixURL, base: base, label: RecoveryNames.mix(complete: complete), ending: ending)
            } catch {
                RecLog.write("Failed to mix the leftover \(raw.lastPathComponent): \(error)")
                failure = error.localizedDescription
                // Only what this mix wrote: there was no such file before it
                if (error as? RecordingMixer.StallError)?.drained != false {
                    try? FileManager.default.removeItem(at: mixURL)
                }
            }
        }
        guard let final = finalURL else {
            let reason = failure ?? "Unknown error."
            let line = "\"%@\" " + what + " " + String(format: "Mixing its audio now failed: %@", reason).replacingOccurrences(of: "%", with: "%%") + " " + separate
            let label = tracks >= 2 ? RecoveryNames.recording(complete: complete, mixed: false, tracks: tracks) : RecoveryNames.recovered
            return rename(leftover, label, line)
        }
        let mixed = String(format: "\"%@\" ", final.lastPathComponent) + what + " " + "Its audio was mixed now."
        let kept = "The recording as it was written, with its audio tracks separate, is kept as \"%@\"."
        return rename(leftover, RecoveryNames.recording(complete: complete, mixed: true, tracks: tracks), mixed.replacingOccurrences(of: "%", with: "%%") + " " + kept)
    }
}
