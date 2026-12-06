//
//  RecoveryTests.swift
//  Launch recovery (RecordingRecovery.recover) on what a crash leaves in the save folder
//

import AVFoundation
import Foundation

/// An AAC file of `seconds` of tone, closed, as an audio-only recording is written
func toneFile(_ url: URL, seconds: Int) throws {
    let file = try AVAudioFile(forWriting: url, settings: TestMovie.aac)
    let pcm = try require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 48000), "buffer")
    pcm.frameLength = 48000
    let data = try require(pcm.floatChannelData, "float data")
    for channel in 0..<Int(file.processingFormat.channelCount) {
        for frame in 0..<48000 { data[channel][frame] = 0.3 * Float(sin(2 * Double.pi * 440 * Double(frame) / 48000)) }
    }
    for _ in 0..<seconds { try file.write(from: pcm) }
    file.close()
}

func recoveryTests() async {
    let system: Loudness = { $0 < 1.5 ? 0.2 : 0 }
    let microphone: Loudness = { $0 >= 1.5 ? 0.3 : 0 }
    let settings = ["mp4": TestMovie.aac]
    func names(in folder: URL) throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) }

    await test("Recovery: each leftover gets a name that says what it is, a closed recording its mix, and nothing is deleted") {
        let folder = try Suite.folder("recovery")
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
        let garbage = Data(repeating: 7, count: 5000)
        try garbage.write(to: file("Recording at A.recording.mp4"))
        try await TestMovie.write(to: file("Recording at B.recording.mp4"), seconds: 3, audio: [system, microphone])
        try await TestMovie.write(to: file("Recording at C.recording.mp4"), seconds: 2, audio: [microphone])
        try garbage.write(to: file("Recording at D.mixing.mp4"))
        try await TestMovie.write(to: file("Recording at D.recording.mp4"), seconds: 3, audio: [system, microphone])
        try garbage.write(to: file("Recording at E.recording.m4a"))
        try toneFile(file("Recording at F.recording.m4a"), seconds: 2)
        let package = file("Recording at G.recording.qma")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
        try QmaInfo(format: "m4a", encoder: "aac", exportMP3: false).write(package: package)
        try garbage.write(to: package.appendingPathComponent("sys.m4a"))
        try toneFile(package.appendingPathComponent("mic.m4a"), seconds: 2)
        try garbage.write(to: file("Recording at H.mixing.mp3"))

        let found = RecordingFileStore(directory: folder.path).leftovers()
        expectEqual(found.count, 9, "every leftover is found")
        let lines = await RecordingRecovery.recover(found, audioSettings: settings) { _ in }
        expectEqual(lines.count, found.count, "one paragraph about each")
        expectEqual(try names(in: folder), [
            "Recording at A (damaged).mp4",
            "Recording at B.mp4", "Recording at B (unmixed, 2 audio tracks).mp4",
            "Recording at C (recovered).mp4",
            "Recording at D (incomplete mix).mp4", "Recording at D.mp4", "Recording at D (unmixed, 2 audio tracks).mp4",
            "Recording at E (damaged).m4a",
            "Recording at F (recovered).m4a",
            "Recording at G (recovered).qma",
            "Recording at H (incomplete mix).mp3",
        ], "the folder afterwards")
        expectEqual(try await TestMovie.trackCounts(of: file("Recording at B.mp4")), [1, 1], "the mix has one audio track")
        expectEqual(try await TestMovie.trackCounts(of: file("Recording at B (unmixed, 2 audio tracks).mp4")), [1, 2], "the recording keeps both")
        expectEqual(try Data(contentsOf: file("Recording at D (incomplete mix).mp4")), garbage, "an interrupted mix is moved out of the way, not overwritten")
        expectEqual(try Data(contentsOf: file("Recording at A (damaged).mp4")), garbage, "a damaged recording is only renamed")
        func line(_ name: String) -> String { lines.first { $0.contains("\"\(name)\"") } ?? "" }
        expect(line("Recording at A (damaged).mp4").contains("cannot be opened"), "damaged: \(lines)")
        expect(line("Recording at B.mp4").contains("complete recording") && line("Recording at B.mp4").contains("mixed now"), "mixed: \(lines)")
        expect(line("Recording at C (recovered).mp4").contains("failed") && !line("Recording at C (recovered).mp4").contains("two separate audio tracks"), "not mixable: \(lines)")
        expect(line("Recording at E (damaged).m4a").contains("cannot be opened"), "an audio file that does not open: \(lines)")
        expect(line("Recording at F (recovered).m4a").contains("not finished (2s); its last seconds may be missing"), "an audio file that opens, with its length: \(lines)")
        expect(line("Recording at G (recovered).qma").contains("sys.m4a cannot be opened"), "a package says which file does not open: \(lines)")
        expect(line("Recording at H (incomplete mix).mp3").contains("MP3"), "an interrupted conversion: \(lines)")
        expect(line("Recording at D (incomplete mix).mp4").contains("can be deleted"), "an interrupted mix: \(lines)")
        expect(!lines.joined().contains("could not be renamed"), "every leftover was renamed: \(lines)")
        expect(RecordingFileStore(directory: folder.path).leftovers().isEmpty, "nothing is left to recover at the next launch")
    }

    await test("Recovery: a recording that was never closed is mixed under the recovered names") {
        let run = try TestRecording(folder: "recovery-writing", settings: ["remuxAudio": true, "recordWinSound": true])
        try run.writer.prepareVideo(width: 320, height: 240)
        run.writer.startCapturing()
        // Past one fragment interval, so that the file on disk opens without having been closed
        try run.feed(from: 0, to: 12)
        let snapshot = try Suite.folder("recovery-unclosed").appendingPathComponent("Recording at U.recording.mp4")
        var copied = false
        for _ in 0..<50 where !copied {
            try? FileManager.default.removeItem(at: snapshot)
            try FileManager.default.copyItem(at: run.recording.rawURL, to: snapshot)
            if let seconds = await RecordingMixer.inspect(snapshot).seconds, seconds >= 9 { copied = true } else { usleep(100_000) }
        }
        _ = try await run.close()
        expect(copied, "a fragment reached the disk")
        let unclosed = await RecordingMixer.inspect(snapshot)
        expect(unclosed.fragmented && unclosed.mixable, "a recording as a crash leaves it: still in fragments, with its three tracks")
        let folder = snapshot.deletingLastPathComponent()
        let lines = await RecordingRecovery.recover(RecordingFileStore(directory: folder.path).leftovers(), audioSettings: settings) { _ in }
        expectEqual(try names(in: folder), ["Recording at U (recovered).mp4", "Recording at U (recovered, unmixed, 2 audio tracks).mp4"], "the folder afterwards")
        expect(lines.count == 1 && lines[0].contains("not finished") && lines[0].contains("mixed now"), "the report: \(lines)")
    }

    await test("Recovery: the folders recorded to are remembered most recent first, a few at most") {
        var list = [String]()
        for name in ["/Users/me/Desktop", "/Users/me/Movies/", "/Users/me/Desktop", "/Volumes/Disk/Meetings/../Meetings"] {
            list = RecordingFolders.remembering(name, in: list)
        }
        expectEqual(list, ["/Volumes/Disk/Meetings", "/Users/me/Desktop", "/Users/me/Movies"], "each once, the last one written to first")
        expectEqual(RecordingFolders.remembering("", in: list), list, "no folder, nothing remembered")
        var many = list
        for number in 1...20 { many = RecordingFolders.remembering("/Users/me/Folder \(number)", in: many) }
        expectEqual(many.count, RecordingFolders.limit, "never more than the limit")
        expectEqual(many.first, "/Users/me/Folder 20", "the newest first")
        expect(!many.contains("/Users/me/Desktop"), "the ones written to longest ago go")
        expectEqual(RecordingFolders.forgetting(["/Users/me/Desktop/", "/Users/me/Elsewhere"], in: list), ["/Volumes/Disk/Meetings", "/Users/me/Movies"], "forgotten by its path")
        expectEqual(RecordingFolders.forgetting(list, in: list, keeping: ["/Users/me/Movies/"]), ["/Users/me/Movies"], "but not while a recording is being written there")
        expect(RecordingFolders.volumeIsAway("/Volumes/Disk/Meetings") { _ in false }, "a folder on a disk that is not connected")
        expect(!RecordingFolders.volumeIsAway("/Volumes/Disk/Meetings") { $0 == "/Volumes/Disk" }, "a folder that is gone from a disk that is there")
        expect(!RecordingFolders.volumeIsAway("/Users/me/Desktop") { _ in false }, "a folder on the startup disk")
    }

    await test("Recovery: every folder recorded to is searched; one that is gone or clean is forgotten, one that cannot be read is passed over") {
        let root = try Suite.folder("recovery-folders")
        func folder(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        let current = try folder("current"), earlier = try folder("earlier"), clean = try folder("clean"), locked = try folder("locked")
        let gone = root.appendingPathComponent("gone"), file = root.appendingPathComponent("a file")
        try Data("not a folder".utf8).write(to: file)
        let garbage = Data(repeating: 7, count: 5000)
        try await TestMovie.write(to: current.appendingPathComponent("Recording at A.recording.mp4"), seconds: 2, audio: [system, microphone])
        try await TestMovie.write(to: earlier.appendingPathComponent("Recording at B.recording.mp4"), seconds: 2, audio: [system, microphone])
        try garbage.write(to: earlier.appendingPathComponent("Recording at C.mixing.mp4"))
        // Not the app's: another prefix, and a final name
        try garbage.write(to: earlier.appendingPathComponent("Meeting.recording.mp4"))
        try garbage.write(to: clean.appendingPathComponent("Recording at D.mp4"))
        try garbage.write(to: locked.appendingPathComponent("Recording at E.recording.mp4"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        expect(RecordingFileStore(directory: locked.path).leftoversIfReadable() == nil, "a folder that may not be listed says nothing about its files")
        expectEqual(RecordingFileStore(directory: locked.path).leftovers().count, 0, "and has no leftovers to take")

        let away = "/Volumes/Holdfast Test Disk That Is Not Connected/Meetings"
        let remembered = [earlier, clean, locked, gone, file, current].map { RecordingFolders.standard($0.path) } + [away]
        let search = RecordingRecovery.search(current: current.path, remembered: remembered)
        expectEqual(search.found.map(\.path), [current.path, RecordingFolders.standard(earlier.path)], "the folders with leftovers, the save folder first and once")
        expectEqual(search.found.map { $0.leftovers.map { $0.url.lastPathComponent } }, [["Recording at A.recording.mp4"], ["Recording at B.recording.mp4", "Recording at C.mixing.mp4"]], "only the app's own unfinished files")
        expectEqual(Set(search.forget), Set([clean, gone, file].map { RecordingFolders.standard($0.path) }), "forgotten: without leftovers, gone, no folder; kept: unreadable, and on a disk that is away")
        // A save folder that was never recorded to is not in the list, and nothing is to be forgotten of it
        expectEqual(RecordingRecovery.search(current: clean.path, remembered: []).forget, [], "nothing to forget of a folder that is not remembered")
        expect(RecordingRecovery.search(current: gone.path, remembered: []).found.isEmpty, "a save folder that is gone has nothing")

        let recovered = await RecordingRecovery.recover(folders: search.found, audioSettings: settings) { _ in }
        expectEqual(try names(in: current), ["Recording at A.mp4", "Recording at A (unmixed, 2 audio tracks).mp4"], "the save folder afterwards")
        expectEqual(try names(in: earlier), ["Recording at B.mp4", "Recording at B (unmixed, 2 audio tracks).mp4", "Recording at C (incomplete mix).mp4", "Meeting.recording.mp4"],
                    "the earlier folder afterwards: its recording mixed, nothing deleted, the file of another app untouched")
        expectEqual(recovered.cleared, [current, earlier].map { RecordingFolders.standard($0.path) }, "both hold no leftovers any more")
        // One report: each folder named, with a paragraph about each of its files
        let sections = recovered.message.components(separatedBy: "Found in ")
        expectEqual(sections.count, 3, "a part for each folder: \(recovered.message)")
        expect(sections[1].hasPrefix(current.path + " from an earlier run") && sections[1].contains("\"Recording at A.mp4\"") && !sections[1].contains("Recording at B"), "the save folder's: \(sections[1])")
        expect(sections[2].hasPrefix(RecordingFolders.standard(earlier.path) + " from an earlier run") && sections[2].contains("\"Recording at B.mp4\"")
               && sections[2].contains("\"Recording at C (incomplete mix).mp4\""), "the earlier folder's: \(sections[2])")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        expectEqual(try names(in: locked), ["Recording at E.recording.mp4"], "the folder that could not be read is as it was")
        let next = RecordingRecovery.search(current: current.path, remembered: RecordingFolders.forgetting(search.forget + recovered.cleared, in: remembered))
        expectEqual(next.found.map(\.path), [RecordingFolders.standard(locked.path)], "and is searched again at the next launch, now that it can be read")
        expect(next.forget.isEmpty, "the disk that is away stays remembered: \(next.forget)")
    }

    await test("Recovery: a folder whose leftover cannot be renamed stays remembered") {
        let root = try Suite.folder("recovery-stuck")
        let raw = root.appendingPathComponent("Recording at S.recording.m4a")
        try Data(repeating: 7, count: 5000).write(to: raw)
        // Listed, but nothing in it can be renamed
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path) }
        let search = RecordingRecovery.search(current: root.path, remembered: [RecordingFolders.standard(root.path)])
        expectEqual(search.found.count, 1, "found")
        let recovered = await RecordingRecovery.recover(folders: search.found, audioSettings: settings) { _ in }
        expect(recovered.message.contains("could not be renamed"), "the report says so: \(recovered.message)")
        expect(recovered.cleared.isEmpty && search.forget.isEmpty, "the folder is looked into again at the next launch")
        expect(FileManager.default.fileExists(atPath: raw.path), "and the file is where it was")
    }

    await test("Recovery: a mix that cannot be moved away is not overwritten, and the recording is only renamed") {
        let folder = try Suite.folder("recovery-in-the-way")
        let raw = folder.appendingPathComponent("Recording at W.recording.mp4")
        try await TestMovie.write(to: raw, seconds: 2, audio: [system, microphone])
        let inTheWay = folder.appendingPathComponent("Recording at W.mixing.mp4")
        try Data("earlier mix".utf8).write(to: inTheWay)
        let leftover = try require(RecordingFileStore(directory: folder.path).leftovers().first { !$0.isMix }, "the recording")
        let line = await RecordingRecovery.recover(leftover, audioSettings: TestMovie.aac) { _ in }
        expect(line.contains("in the way"), "says why it was not mixed: \(line)")
        expectEqual(try names(in: folder), ["Recording at W.mixing.mp4", "Recording at W (unmixed, 2 audio tracks).mp4"], "the folder afterwards")
        expectEqual(try Data(contentsOf: inTheWay), Data("earlier mix".utf8), "the file in the way is untouched")
    }

    await test("Recovery: sound-only .qma killed mid-merge cleans sys.mixing.*, merges backup with spans, and cleans orphaned spans") {
        let folder = try Suite.folder("recovery-qma-mid-merge")
        // Case 1: already-renamed `.qma` package killed mid-merge (contains `sys.mixing.m4a`, `sys-backup.m4a`, plus spans beside it)
        let closedPkg = folder.appendingPathComponent("Recording at M.qma")
        try FileManager.default.createDirectory(at: closedPkg, withIntermediateDirectories: false)
        try QmaInfo(format: "m4a", encoder: "aac", exportMP3: false).write(package: closedPkg)
        // Tap silent from 1..<2 s, backup has 1000 Hz throughout
        try TestMovie.writeAudio(to: closedPkg.appendingPathComponent("sys.m4a"), seconds: 3) { $0 >= 1 && $0 < 2 ? 0 : 0.2 }
        try TestMovie.writeAudio(to: closedPkg.appendingPathComponent("sys-backup.m4a"), seconds: 3) { _ in 0.25 }
        try toneFile(closedPkg.appendingPathComponent("mic.m4a"), seconds: 3)
        try Data("partial merge".utf8).write(to: closedPkg.appendingPathComponent("sys.mixing.m4a"))
        let closedSpans = RecordingFileStore.tapSpansURL(base: folder.appendingPathComponent("Recording at M").path)
        try (TapSpans.line(alive: 0) + TapSpans.line(dead: 1) + TapSpans.line(alive: 2)).write(to: closedSpans, atomically: true, encoding: .utf8)

        // Case 2: `.recording.qma` killed mid-merge
        let rawPkg = folder.appendingPathComponent("Recording at N.recording.qma")
        try FileManager.default.createDirectory(at: rawPkg, withIntermediateDirectories: false)
        try QmaInfo(format: "m4a", encoder: "aac", exportMP3: false).write(package: rawPkg)
        try TestMovie.writeAudio(to: rawPkg.appendingPathComponent("sys.m4a"), seconds: 3) { $0 >= 1 && $0 < 2 ? 0 : 0.2 }
        try TestMovie.writeAudio(to: rawPkg.appendingPathComponent("sys-backup.m4a"), seconds: 3) { _ in 0.25 }
        try toneFile(rawPkg.appendingPathComponent("mic.m4a"), seconds: 3)
        try Data("partial merge".utf8).write(to: rawPkg.appendingPathComponent("sys.mixing.m4a"))
        let rawSpans = RecordingFileStore.tapSpansURL(base: folder.appendingPathComponent("Recording at N").path)
        try (TapSpans.line(alive: 0) + TapSpans.line(dead: 1) + TapSpans.line(alive: 2)).write(to: rawSpans, atomically: true, encoding: .utf8)

        // Case 3: orphaned spans with no matching leftover
        let orphanTap = RecordingFileStore.tapSpansURL(base: folder.appendingPathComponent("Recording at Orphan").path)
        let orphanCall = RecordingFileStore.callSpansURL(base: folder.appendingPathComponent("Recording at Orphan").path)
        try TapSpans.line(alive: 0).write(to: orphanTap, atomically: true, encoding: .utf8)
        try TapSpans.line(alive: 0).write(to: orphanCall, atomically: true, encoding: .utf8)

        let store = RecordingFileStore(directory: folder.path)
        expectEqual(Set(store.orphanedSpans().map(\.lastPathComponent)), ["Recording at Orphan.tap-alive.txt", "Recording at Orphan.call-alive.txt"], "only truly orphaned spans are flagged")

        let search = RecordingRecovery.search(current: folder.path, remembered: [])
        expectEqual(Set(search.found.flatMap(\.leftovers).map { $0.url.lastPathComponent }), ["Recording at M.qma", "Recording at N.recording.qma"], "both mid-merge packages detected")
        let recovered = await RecordingRecovery.recover(folders: search.found, audioSettings: settings) { _ in }
        expect(!FileManager.default.fileExists(atPath: closedPkg.appendingPathComponent("sys.mixing.m4a").path), "stale sys.mixing.m4a removed from closed package")
        expect(FileManager.default.fileExists(atPath: closedPkg.appendingPathComponent("sys-tap.m4a").path), "original tap kept inside closed package")
        expect(try TestMovie.level(of: closedPkg.appendingPathComponent("sys.m4a"), from: 1.2, to: 1.8) > 0.1, "outage in closed package filled from backup")
        let recoveredN = folder.appendingPathComponent("Recording at N (recovered).qma")
        expect(FileManager.default.fileExists(atPath: recoveredN.path), ".recording.qma renamed to (recovered).qma")
        expect(!FileManager.default.fileExists(atPath: recoveredN.appendingPathComponent("sys.mixing.m4a").path), "stale sys.mixing.m4a removed from recovered package")
        expect(try TestMovie.level(of: recoveredN.appendingPathComponent("sys.m4a"), from: 1.2, to: 1.8) > 0.1, "outage in recovered package filled from backup")
        expect(!FileManager.default.fileExists(atPath: closedSpans.path) && !FileManager.default.fileExists(atPath: rawSpans.path), "spans removed after merge")
        expect(!FileManager.default.fileExists(atPath: orphanTap.path) && !FileManager.default.fileExists(atPath: orphanCall.path), "orphaned spans cleaned up")
        expect(store.leftovers().isEmpty && recovered.cleared == [RecordingFolders.standard(folder.path)], "folder is clean afterwards")
    }

    await test("Recovery: failed mid-merge .qma reports merge failure and preserves spans; standalone audio-only tap leftovers keep spans") {
        let folder = try Suite.folder("recovery-qma-failed-merge")
        let garbage = Data(repeating: 7, count: 4096)

        // Case 1: closed `.qma` mid-merge with corrupt `sys.m4a` -> merge fails, report says so, spans preserved
        let badClosed = folder.appendingPathComponent("Recording at BadClosed.qma")
        try FileManager.default.createDirectory(at: badClosed, withIntermediateDirectories: false)
        try QmaInfo(format: "m4a", encoder: "aac", exportMP3: false).write(package: badClosed)
        try garbage.write(to: badClosed.appendingPathComponent("sys.m4a"))
        try TestMovie.writeAudio(to: badClosed.appendingPathComponent("sys-backup.m4a"), seconds: 2) { _ in 0.25 }
        try toneFile(badClosed.appendingPathComponent("mic.m4a"), seconds: 2)
        try Data("partial".utf8).write(to: badClosed.appendingPathComponent("sys.mixing.m4a"))
        let badClosedSpans = RecordingFileStore.tapSpansURL(base: folder.appendingPathComponent("Recording at BadClosed").path)
        try TapSpans.line(alive: 0).write(to: badClosedSpans, atomically: true, encoding: .utf8)

        // Case 2: `.recording.qma` with corrupt `sys.m4a` + valid `sys-backup.m4a` + valid `mic.m4a` + spans
        let badRaw = folder.appendingPathComponent("Recording at BadRaw.recording.qma")
        try FileManager.default.createDirectory(at: badRaw, withIntermediateDirectories: false)
        try QmaInfo(format: "m4a", encoder: "aac", exportMP3: false).write(package: badRaw)
        try garbage.write(to: badRaw.appendingPathComponent("sys.m4a"))
        try TestMovie.writeAudio(to: badRaw.appendingPathComponent("sys-backup.m4a"), seconds: 2) { _ in 0.25 }
        try toneFile(badRaw.appendingPathComponent("mic.m4a"), seconds: 2)
        let badRawSpans = RecordingFileStore.tapSpansURL(base: folder.appendingPathComponent("Recording at BadRaw").path)
        try TapSpans.line(alive: 0).write(to: badRawSpans, atomically: true, encoding: .utf8)

        // Case 3: standalone audio-only tap leftovers (backup sorts before tap!) + spans
        let standaloneTap = folder.appendingPathComponent("Recording at Solo.recording.m4a")
        let standaloneBackup = folder.appendingPathComponent("Recording at Solo (system audio backup).recording.m4a")
        let standaloneCall = folder.appendingPathComponent("Recording at Solo (call audio).recording.m4a")
        try toneFile(standaloneTap, seconds: 2)
        try toneFile(standaloneBackup, seconds: 2)
        try toneFile(standaloneCall, seconds: 2)
        let soloSpans = RecordingFileStore.tapSpansURL(base: folder.appendingPathComponent("Recording at Solo").path)
        let soloCallSpans = RecordingFileStore.callSpansURL(base: folder.appendingPathComponent("Recording at Solo").path)
        try TapSpans.line(alive: 0).write(to: soloSpans, atomically: true, encoding: .utf8)
        try TapSpans.line(alive: 0).write(to: soloCallSpans, atomically: true, encoding: .utf8)

        let search = RecordingRecovery.search(current: folder.path, remembered: [])
        let recovered = await RecordingRecovery.recover(folders: search.found, audioSettings: settings) { _ in }
        expect(recovered.message.contains("merging its system audio failed") && recovered.message.contains("sys-backup.m4a"),
               "closed mid-merge failure explicitly reported: \(recovered.message)")
        expect(!recovered.message.contains("its incomplete temporary file was cleaned up"),
               "does not misreport failed merge as cleaned up: \(recovered.message)")
        expect(FileManager.default.fileExists(atPath: badClosedSpans.path), "closed failed-merge spans survive recover(folders:)")
        expect(FileManager.default.fileExists(atPath: badRawSpans.path), ".recording.qma failed-merge spans survive rename + post-recovery scan")
        expect(FileManager.default.fileExists(atPath: soloSpans.path) && FileManager.default.fileExists(atPath: soloCallSpans.path),
               "standalone audio-only unmerged backup keeps its spans even though backup sorts before tap")
        // A second launch's search must not flag any of these three sets of spans as orphaned
        let nextLaunch = RecordingRecovery.search(current: folder.path, remembered: [])
        expect(nextLaunch.orphanedSpans.isEmpty, "next launch search preserves all unmerged spans: \(nextLaunch.orphanedSpans.map(\.lastPathComponent))")
        expect(RecordingFileStore(directory: folder.path).orphanedSpans().isEmpty, "store.orphanedSpans() also preserves all unmerged spans")
    }

    await test("Recovery: mid-merge .qma with FLAC and Opus packages merges cleanly with configured audioQuality") {
        let folder = try Suite.folder("recovery-qma-flac-opus")
        for format in [AudioFormat.flac, .opus] {
            let pkg = folder.appendingPathComponent("Recording at \(format.rawValue).qma")
            try FileManager.default.createDirectory(at: pkg, withIntermediateDirectories: false)
            let ext = format.packageFileEnding
            let fmtSettings = MovieWriter.audioSettings(format: format.rawValue, quality: 192, videoFormat: nil)
            try QmaInfo(format: ext, encoder: format.rawValue, exportMP3: false).write(package: pkg)
            try TestMovie.writeAudio(to: pkg.appendingPathComponent("sys.\(ext)"), seconds: 2.2, settings: fmtSettings) { $0 >= 0.7 && $0 < 1.4 ? 0 : 0.2 }
            try TestMovie.writeAudio(to: pkg.appendingPathComponent("sys-backup.\(ext)"), seconds: 2.2, settings: fmtSettings) { _ in 0.25 }
            try TestMovie.writeAudio(to: pkg.appendingPathComponent("mic.\(ext)"), seconds: 2.2, settings: fmtSettings) { _ in 0.1 }
            try Data("partial".utf8).write(to: pkg.appendingPathComponent("sys.mixing.\(ext)"))
            let spans = RecordingFileStore.tapSpansURL(base: folder.appendingPathComponent("Recording at \(format.rawValue)").path)
            try (TapSpans.line(alive: 0) + TapSpans.line(dead: 0.7) + TapSpans.line(alive: 1.4)).write(to: spans, atomically: true, encoding: .utf8)
        }
        let search = RecordingRecovery.search(current: folder.path, remembered: [])
        let recovered = await RecordingRecovery.recover(folders: search.found, audioSettings: settings, audioQuality: 192) { _ in }
        for format in [AudioFormat.flac, .opus] {
            let pkg = folder.appendingPathComponent("Recording at \(format.rawValue).qma")
            let ext = format.packageFileEnding
            expect(FileManager.default.fileExists(atPath: pkg.appendingPathComponent("sys-tap.\(ext)").path), "\(format): tap kept after mid-merge recovery")
            expect(try TestMovie.level(of: pkg.appendingPathComponent("sys.\(ext)"), from: 0.85, to: 1.25) > 0.1, "\(format): outage filled from backup")
            let spans = RecordingFileStore.tapSpansURL(base: folder.appendingPathComponent("Recording at \(format.rawValue)").path)
            expect(!FileManager.default.fileExists(atPath: spans.path), "\(format): spans removed after successful merge")
        }
        expectEqual(recovered.cleared, [RecordingFolders.standard(folder.path)], "folder cleared after FLAC/Opus mid-merge recovery")
    }
}
