//
//  QmaPlayer.swift
//  Holdfast
//
//  Created by apple on 2024/6/28.
//

import Foundation
import AVFoundation
import SwiftUI

struct QmaPlayerView: View {
    @Binding var document: QmaPackage
    let fileURL: URL?
    @State private var overPlay: Bool = false
    @State private var overStop: Bool = false
    @State private var overSave: Bool = false
    @State private var overExport: Bool = false
    @StateObject private var audioPlayerManager = AudioPlayerManager()
    
    var body: some View {
        ZStack(alignment: .top) {
            VisualEffectView().ignoresSafeArea()
            if fileURL != nil {
                VStack(spacing: 3) {
                PlayerSlider(percentage: $audioPlayerManager.progress, audioLength: $audioPlayerManager.audioLength){ editing in
                    if !editing {
                        let newTime = audioPlayerManager.progress * audioPlayerManager.audioLength
                        audioPlayerManager.seek(to: newTime)
                        audioPlayerManager.shouldPlay = false
                    } else {
                        if audioPlayerManager.isPlaying {
                            audioPlayerManager.pause()
                            audioPlayerManager.shouldPlay = true
                        }
                    }
                }
                .frame(height: 30)
                .keepsWindowStill()
                .accessibilityRepresentation {
                    Slider(value: position, in: 0...max(audioPlayerManager.audioLength, 1), step: 10) { Text("Position") }
                        .accessibilityValue(Timeline.lengthText(audioPlayerManager.progress * audioPlayerManager.audioLength))
                }
                .help("Position")
                .disabled(audioPlayerManager.exporting)
                
                HStack(spacing: 4) {
                    Rectangle().opacity(0.00001).frame(width: 30)
                    Spacer()
                    Button {
                        audioPlayerManager.stop()
                    } label: {
                        ZStack {
                            Rectangle()
                                .cornerRadius(6)
                                .foregroundColor(.secondary.opacity(overStop ? 0.1 : 0.00001))
                            Image(systemName: "stop.fill")
                                .font(.system(size: 20))
                        }
                    }
                    .buttonStyle(.plain)
                    .help("Stop")
                    .accessibilityLabel("Stop")
                    .frame(width: 30, height: 30)
                    .disabled(audioPlayerManager.exporting)
                    .onHover { hovering in overStop = hovering }
                    
                    Button {
                        if audioPlayerManager.isPlaying {
                            audioPlayerManager.pause()
                        } else {
                            audioPlayerManager.play()
                        }
                    } label: {
                        ZStack {
                            Rectangle()
                                .cornerRadius(6)
                                .foregroundColor(.secondary.opacity(overPlay ? 0.1 : 0.00001))
                            Image(systemName: audioPlayerManager.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 30))
                        }
                    }
                    .buttonStyle(.plain)
                    .help("Play / Pause")
                    .accessibilityLabel(audioPlayerManager.isPlaying ? "Pause" : "Play")
                    .frame(width: 35, height: 35)
                    .padding(.leading, 2)
                    .disabled(audioPlayerManager.exporting)
                    .onHover { hovering in overPlay = hovering }
                    
                    Button {
                        saveQMA()
                    } label: {
                        ZStack {
                            Rectangle()
                                .cornerRadius(6)
                                .foregroundColor(.secondary.opacity(overSave ? 0.1 : 0.00001))
                            Image("save")
                                .resizable()
                                .scaledToFit()
                                .frame(width: 16.5)
                                .foregroundColor(.primary)
                        }
                    }
                    .buttonStyle(.plain)
                    .help("Save Changes")
                    .accessibilityLabel("Save Changes")
                    .frame(width: 30, height: 30)
                    .disabled(audioPlayerManager.exporting)
                    .onHover { hovering in overSave = hovering }
                    
                    Spacer()
                    
                    Button {
                        saveQMA()
                        audioPlayerManager.export()
                    } label: {
                        ZStack {
                            Rectangle()
                                .cornerRadius(6)
                                .foregroundColor(.secondary.opacity(overExport ? 0.1 : 0.00001))
                            if audioPlayerManager.exporting {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "square.and.arrow.up")
                                    .font(.system(size: 18))
                                    .foregroundColor(.secondary)
                                    .offset(y: -2)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .help("Export")
                    .accessibilityLabel("Export")
                    .frame(width: 30, height: 30)
                    .disabled(!audioPlayerManager.isLoaded || audioPlayerManager.exporting || audioPlayerManager.isExportPanelOpen)
                    .onHover { hovering in overExport = hovering }
                }
                
                HStack(spacing: 14) {
                    volume("System Audio Volume", symbol: "speaker.wave.2.fill", value: $audioPlayerManager.sysVol)
                    volume("Microphone Volume", symbol: "mic.fill", value: $audioPlayerManager.micVol)
                }
                }.padding().padding(.top, -14)
            } else {
                Text("No audio package file is open.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            if let fileURL { loadPackage(at: fileURL) }
        }
        .onChange(of: fileURL) { _, newURL in
            guard let newURL else {
                audioPlayerManager.reset()
                return
            }
            if audioPlayerManager.isLoaded {
                audioPlayerManager.updatePackageURL(newURL)
            } else {
                loadPackage(at: newURL)
            }
        }
        .background(WindowAccessor(onWindowOpen: { w in
            guard let w else { return }
            w.setContentSize(CGSize(width: 400, height: 100))
            w.isMovableByWindowBackground = true
            w.titlebarAppearsTransparent = true
            ScreenSharingPrivacy.apply(to: w)
        }, onWindowClose: { audioPlayerManager.reset() }))
    }

    private func loadPackage(at url: URL) {
        do {
            try audioPlayerManager.loadAudioFiles(package: url, info: document.info)
        } catch {
            UserNotice.showAlertLater(title: "Recording Not Opened", message: String(format: "The audio files of %@ could not be opened: %@", url.lastPathComponent, error.localizedDescription))
        }
    }
    
    /// The playing position in seconds, for accessibility: setting it seeks
    private var position: Binding<Double> {
        Binding(get: { audioPlayerManager.progress * audioPlayerManager.audioLength },
                set: { audioPlayerManager.seek(to: min(max(0, $0), audioPlayerManager.audioLength)) })
    }

    /// One track's volume, from 0 to 400 %
    private func volume(_ title: String, symbol: String, value: Binding<Float>) -> some View {
        HStack(spacing: 2) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text("\(Int(value.wrappedValue * 100))%").foregroundColor(.secondary).frame(width: 40).accessibilityHidden(true)
            VolumeSlider(percentage: value, maxValue: 4)
                .frame(height: 16)
                .keepsWindowStill()
                .accessibilityRepresentation {
                    Slider(value: value, in: 0...4, step: 0.1) { Text(title) }
                        .accessibilityValue("\(Int(value.wrappedValue * 100)) %")
                }
                .help(title)
                .disabled(audioPlayerManager.exporting)
        }
    }

    func saveQMA() {
        var save = 0
        if document.info.sysVol != audioPlayerManager.sysVol {
            document.info.sysVol = audioPlayerManager.sysVol
            save += 1
        }
        if document.info.micVol != audioPlayerManager.micVol {
            document.info.micVol = audioPlayerManager.micVol
            save += 1
        }
        if save != 0 {
            NSApp.sendAction(#selector(NSDocument.save(_:)), to: nil, from: nil)
        }
    }
}

extension View {
    /// The window moves by its background, so a drag on a drawn control would move the window instead: inside a
    /// plain button it reaches the control.
    func keepsWindowStill() -> some View {
        Button {} label: { self }.buttonStyle(.plain)
    }
}

struct VisualEffectView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let effectView = NSVisualEffectView()
        effectView.state = .active
        return effectView
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
    }
}

struct VolumeSlider: View {
    @Binding var percentage: Float
    @State var maxValue: Float = 1.0
    @State private var isDragging = false
    @State private var isHover = false

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Group {
                    Rectangle()
                        .foregroundColor(.secondary.opacity(0.2))
                    Rectangle()
                        .foregroundColor(.accentColor)
                        .frame(width: geometry.size.width * CGFloat(min(1.0, self.percentage / maxValue)))
                }.frame(height: 5).cornerRadius(12)
                Circle()
                    .shadow(radius: 1)
                    .foregroundColor(.white)
                    .opacity(isHover || isDragging ? 1.0 : 0.00001)
                    .frame(width: 16, height: 16)
                    .offset(x: geometry.size.width * CGFloat(min(1.0, self.percentage / maxValue)) - 8)
            }.onHover { hovering in isHover = hovering }
                .compositingGroup()
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard geometry.size.width > 0 else { return }
                        self.percentage = min(max(0, Float(value.location.x / geometry.size.width) * maxValue), maxValue)
                        self.isDragging = true
                    }
                    .onEnded { value in
                        guard geometry.size.width > 0 else { return }
                        self.percentage = min(max(0, Float(value.location.x / geometry.size.width) * maxValue), maxValue)
                        self.isDragging = false
                    }
                )
        }
    }
}

struct PlayerSlider: View {
    @Binding var percentage: Double
    @Binding var audioLength: TimeInterval
    @State private var isDragging = false
    @State private var isHover = false
    @State private var temporaryPercentage: Double = 0.0 // Temporary value during dragging

    var onEditingChanged: (Bool) -> Void // Callback for editing changes

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 2) {
                // As the menu bar shows a recording's length
                HStack {
                    Text(Timeline.lengthText((isDragging ? temporaryPercentage : percentage) * audioLength))
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(Timeline.lengthText(audioLength))
                        .foregroundColor(.secondary)
                }
                ZStack(alignment: .leading) {
                    Group {
                        Rectangle()
                            .foregroundColor(.secondary.opacity(0.5))
                        Rectangle()
                            .foregroundColor(.secondary)
                            .frame(width: geometry.size.width * CGFloat(min(1.0, self.isDragging ? self.temporaryPercentage : self.percentage)))
                    }.frame(height: 4).cornerRadius(12)
                    if isHover || isDragging {
                        Rectangle()
                            .foregroundColor(.black)
                            .blendMode(.destinationOut)
                            .frame(width: 6, height: 10)
                            .offset(x: geometry.size.width * CGFloat(min(1.0, self.isDragging ? self.temporaryPercentage : self.percentage)) - 3)
                    }
                    Rectangle()
                        .cornerRadius(12)
                        .foregroundColor(.primary)
                        .opacity(isHover || isDragging ? 1.0 : 0.00001)
                        .frame(width: 4, height: 12)
                        .offset(x: geometry.size.width * CGFloat(min(1.0, self.isDragging ? self.temporaryPercentage : self.percentage)) - 2)
                }.onHover { hovering in isHover = hovering }
                    .compositingGroup()
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard geometry.size.width > 0 else { return }
                            // Update temporary percentage during dragging
                            self.temporaryPercentage = min(max(0, Double(value.location.x / geometry.size.width)), 1)
                            self.isDragging = true // Indicate dragging
                            self.onEditingChanged(true) // Notify that editing started
                        }
                        .onEnded { value in
                            // Update the bound percentage value when dragging ends
                            self.percentage = self.temporaryPercentage
                            self.isDragging = false // Indicate dragging ended
                            self.onEditingChanged(false) // Notify that editing ended
                        }
                    )
            }
        }
    }
}

/// A .qma package opened in the player. Only its `info.json` is read and written (`QmaInfo`): the player reads the
/// audio files from disk, and saving a changed volume leaves them as they are.
struct QmaPackage: FileDocument {
    static var readableContentTypes: [UTType] { [.qma, .quickRecorderQma] }
    
    var info: QmaInfo
    
    init(info: QmaInfo = QmaInfo(format: "m4a", encoder: "aac", exportMP3: false)) {
        self.info = info
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.fileWrappers?[QmaInfo.fileName]?.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        info = try QmaInfo.decode(data)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        let package = configuration.existingFile ?? FileWrapper(directoryWithFileWrappers: [:])
        if let old = package.fileWrappers?[QmaInfo.fileName] { package.removeFileWrapper(old) }
        let infoFile = FileWrapper(regularFileWithContents: try info.encoded())
        infoFile.preferredFilename = QmaInfo.fileName
        package.addFileWrapper(infoFile)
        return package
    }
}

class AudioPlayerManager: ObservableObject {
    @Published var progress: Double = 0.0
    @Published var isPlaying: Bool = false
    @Published var shouldPlay: Bool = false
    @Published var exporting: Bool = false
    @Published private(set) var isExportPanelOpen: Bool = false
    @Published private(set) var isLoaded: Bool = false
    @Published var audioLength: TimeInterval = 0
    @Published var sysVol: Float = 1.0 {
        didSet {
            updateSysVol()
        }
    }
    @Published var micVol: Float = 1.0 {
        didSet {
            updateMicVol()
        }
    }
    
    private var engine = AVAudioEngine()
    private var playerNode1 = AVAudioPlayerNode()
    private var playerNode2 = AVAudioPlayerNode()
    private var mixerNode = AVAudioMixerNode()
    /// The player node covering the full `audioLength` (whichever of the two files is longer)
    private var timingNode: AVAudioPlayerNode
    private var timer: Timer?
    private var lastStartTime: TimeInterval = 0
    /// Whether the players hold what is left to play: a pause keeps it, so Play only resumes them
    private var scheduled = false
    private var audioFile1: AVAudioFile?
    private var audioFile2: AVAudioFile?
    private var packageURL: URL?
    /// What the package says about itself; the volumes set here go into its export
    private var info: QmaInfo?
    /// The export's save panel while it is open, and the extension of an export that is not an MP3
    private var exportPanel: NSSavePanel?
    private var exportEnding = "m4a"
    private var outputObserver: NSObjectProtocol?
    private var measureTask: Task<Void, Never>?
    private var loadGeneration: Int = 0
    /// "Level Voices" as the setting was when the package was opened: its two files are then played, and exported,
    /// at the gains the setting gives them, with the volumes set here on top
    private var levelsVoices = false
    /// Those gains as factors: 1 with the setting off, and until the files have been measured
    private var levels: (system: Float, microphone: Float) = (1, 1)
    /// Gains that were measured while the package was playing: they are used from the next pause, stop or change of
    /// position on, so that the loudness does not jump in the middle of a sound
    private var measuredLevels: (system: Float, microphone: Float)?
    
    init() {
        timingNode = playerNode1
        setupAudioEngine()
        // A change of the output (AirPods connected, a call app switching them to the headset profile) stops the
        // engine and uninitializes it: what was playing has stopped
        outputObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            self?.outputChanged()
        }
    }

    deinit {
        measureTask?.cancel()
        stopProgressTimer()
        if let observer = outputObserver { NotificationCenter.default.removeObserver(observer) }
        engine.stop()
    }
    
    /// Attaches the nodes without starting the engine: `play()` starts it on demand, and `loadAudioFiles` connects
    /// each player node with its file's own `processingFormat` so `AVAudioMixerNode` converts rates and channels.
    private func setupAudioEngine() {
        for node in [playerNode1, playerNode2, mixerNode] { engine.attach(node) }
        engine.connect(mixerNode, to: engine.mainMixerNode, format: nil)
    }

    /// Starts the engine unless it runs. False, after telling the user, when it cannot: Play must not show Pause
    /// over an engine that plays nothing.
    private func startEngine() -> Bool {
        if engine.isRunning { return true }
        do {
            try engine.start()
            return true
        } catch {
            UserNotice.showAlertLater(title: "Cannot Play", message: String(format: "The audio output could not be started: %@", error.localizedDescription))
            return false
        }
    }

    /// The engine stopped for a new output. Playing stops where it was; Play resumes from `progress * audioLength`.
    private func outputChanged() {
        playerNode1.stop()
        playerNode2.stop()
        scheduled = false
        stopProgressTimer()
        isPlaying = false
        shouldPlay = false
    }
    
    /// Opens the system audio and microphone files of the package, at the volumes it was saved with
    func loadAudioFiles(package: URL, info: QmaInfo) throws {
        stop()
        engine.stop()
        measureTask?.cancel()
        measureTask = nil
        loadGeneration += 1
        self.info = nil
        packageURL = nil
        audioFile1 = nil
        audioFile2 = nil
        audioLength = 0
        isLoaded = false
        levels = (1, 1)
        measuredLevels = nil

        let system = try AVAudioFile(forReading: info.systemAudio(in: package))
        let microphone = try AVAudioFile(forReading: info.microphone(in: package))
        let sysFormat = system.processingFormat
        let micFormat = microphone.processingFormat
        guard sysFormat.sampleRate > 0, sysFormat.channelCount > 0 else {
            throw RecordingError("The system audio track has an invalid format.")
        }
        guard micFormat.sampleRate > 0, micFormat.channelCount > 0 else {
            throw RecordingError("The microphone track has an invalid format.")
        }

        engine.disconnectNodeOutput(playerNode1)
        engine.disconnectNodeOutput(playerNode2)
        engine.connect(playerNode1, to: mixerNode, format: sysFormat)
        engine.connect(playerNode2, to: mixerNode, format: micFormat)
        self.info = info
        packageURL = package
        audioFile1 = system
        audioFile2 = microphone
        let sysLen = Double(system.length) / sysFormat.sampleRate
        let micLen = Double(microphone.length) / micFormat.sampleRate
        audioLength = max(sysLen, micLen)
        timingNode = sysLen >= micLen ? playerNode1 : playerNode2
        isLoaded = true
        sysVol = info.sysVol
        micVol = info.micVol
        levelsVoices = AppSettings.levelVoices
        if levelsVoices { measureLevels(of: package, info: info, generation: loadGeneration) }
    }

    /// Updates the package path when Finder moves or renames an open `.qma` package so Export reads from the new path.
    func updatePackageURL(_ url: URL) {
        packageURL = url
    }

    /// Measures how loud each of the two files is (`RecordingMixer.packageLeveling`, off the main thread) and plays
    /// them at the gains that follow, as the export mixes them. A package that cannot be measured plays as recorded.
    private func measureLevels(of package: URL, info: QmaInfo, generation: Int) {
        measureTask?.cancel()
        measureTask = Task { @MainActor [weak self] in
            do {
                let applied = try await RecordingMixer.packageLeveling(system: info.systemAudio(in: package), microphone: info.microphone(in: package))
                guard !Task.isCancelled, let self, self.loadGeneration == generation, self.audioFile1 != nil else { return }
                self.measuredLevels = (applied.system.factor, applied.microphone?.factor ?? 1)
                if !self.isPlaying { self.useMeasuredLevels() }
            } catch {
                guard !Task.isCancelled else { return }
                RecLog.write("Level Voices: the package could not be measured: \(error.localizedDescription)")
            }
        }
    }

    private func useMeasuredLevels() {
        guard let measured = measuredLevels else { return }
        measuredLevels = nil
        levels = measured
        updateSysVol()
        updateMicVol()
    }
    
    func play() {
        guard audioFile1 != nil, audioFile2 != nil, audioLength > 0 else { return }
        if !scheduled {
            let resumeTime = progress * audioLength
            let startAt = (resumeTime > 0 && resumeTime < audioLength) ? resumeTime : 0
            guard startEngine(), scheduleFiles(from: startAt) else { return }
            progress = startAt / audioLength
        } else {
            guard startEngine() else { return }
        }
        playerNode1.play()
        playerNode2.play()
        stopProgressTimer()
        startProgressTimer()
        isPlaying = true
    }
    
    func pause() {
        playerNode1.pause()
        playerNode2.pause()
        stopProgressTimer()
        isPlaying = false
        useMeasuredLevels()
    }
    
    func stop() {
        playerNode1.stop()
        playerNode2.stop()
        scheduled = false
        stopProgressTimer()
        lastStartTime = 0
        progress = 0.0
        isPlaying = false
        useMeasuredLevels()
    }

    /// Schedules each file from `time` seconds using that file's own sample rate. Returns false when nothing remains.
    private func scheduleFiles(from time: Double) -> Bool {
        guard let audioFile1, let audioFile2, audioLength > 0 else { return false }
        let clampedTime = min(max(0, time), audioLength)
        let rate1 = audioFile1.processingFormat.sampleRate
        let rate2 = audioFile2.processingFormat.sampleRate
        let startFrame1 = rate1 > 0 ? AVAudioFramePosition(clampedTime * rate1) : audioFile1.length
        let startFrame2 = rate2 > 0 ? AVAudioFramePosition(clampedTime * rate2) : audioFile2.length
        let remaining1 = audioFile1.length - startFrame1
        let remaining2 = audioFile2.length - startFrame2
        guard remaining1 > 0 || remaining2 > 0 else { return false }
        lastStartTime = clampedTime
        if remaining1 > 0 {
            playerNode1.scheduleSegment(audioFile1, startingFrame: startFrame1, frameCount: AVAudioFrameCount(clamping: remaining1), at: nil, completionHandler: nil)
        }
        if remaining2 > 0 {
            playerNode2.scheduleSegment(audioFile2, startingFrame: startFrame2, frameCount: AVAudioFrameCount(clamping: remaining2), at: nil, completionHandler: nil)
        }
        scheduled = true
        return true
    }
    
    func seek(to time: Double) {
        guard audioFile1 != nil, audioFile2 != nil, audioLength > 0 else {
            stop()
            return
        }
        playerNode1.stop()
        playerNode2.stop()
        scheduled = false
        stopProgressTimer()
        useMeasuredLevels()
        
        let clampedTime = min(max(0, time), audioLength)
        guard clampedTime < audioLength else {
            stop()
            return
        }
        progress = clampedTime / audioLength
        if isPlaying || shouldPlay {
            guard startEngine(), scheduleFiles(from: clampedTime) else {
                isPlaying = false
                return
            }
            playerNode1.play()
            playerNode2.play()
            startProgressTimer()
            isPlaying = true
        }
    }
    
    private func startProgressTimer() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, self.audioLength > 0 else { return }
            if let lastRenderTime = self.timingNode.lastRenderTime,
               let playerTime = self.timingNode.playerTime(forNodeTime: lastRenderTime),
               playerTime.sampleRate > 0 {
                let currentTime = self.lastStartTime + Double(playerTime.sampleTime) / playerTime.sampleRate
                self.progress = min(max(0, currentTime / self.audioLength), 1.0)
                if currentTime >= self.audioLength {
                    self.stopProgressTimer()
                    self.stop()
                }
            }
        }
    }
    
    private func stopProgressTimer() {
        timer?.invalidate()
        timer = nil
    }
    
    func reset() {
        measureTask?.cancel()
        measureTask = nil
        loadGeneration += 1
        exportPanel?.cancel(nil)
        exportPanel = nil
        isExportPanelOpen = false
        stop()
        engine.stop()
        playerNode1.reset()
        playerNode2.reset()
        audioFile1 = nil
        audioFile2 = nil
        info = nil
        packageURL = nil
        audioLength = 0
        isLoaded = false
        measuredLevels = nil
    }

    /// Mixes the package at the volumes set here into a file the save panel asks for: in the package's format, or an
    /// MP3 when its checkbox is on. With "Level Voices" (as the setting was when the package was opened) each file
    /// gets its gain as well and the mix goes through the limiter, so the export has the balance the player plays.
    /// Quitting waits for it; the status item shows "Exporting" meanwhile.
    func export() {
        guard !exporting, exportPanel == nil, let packageURL = packageURL, var info = info else { return }
        stop()
        info.sysVol = sysVol
        info.micVol = micVol
        let levelVoices = levelsVoices
        exportEnding = info.mixEnding
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.title = "Export Recording"
        panel.allowsOtherFileTypes = false
        let checkBox = NSButton(checkboxWithTitle: "Export as MP3", target: self, action: #selector(exportFormatChanged(_:)))
        checkBox.state = info.exportMP3 ? .on : .off
        let accessory = NSView(frame: NSRect(origin: .zero, size: checkBox.frame.size))
        accessory.addSubview(checkBox)
        panel.accessoryView = accessory
        exportPanel = panel
        isExportPanelOpen = true
        panel.nameFieldStringValue = packageURL.deletingPathExtension().appendingPathExtension(exportEnding).lastPathComponent
        exportFormatChanged(checkBox)
        panel.begin { [weak self] response in
            guard let self else { return }
            self.exportPanel = nil
            self.isExportPanelOpen = false
            // The panel has asked whether to replace a file of that name, and `allowedContentTypes` makes it the
            // name that is written
            guard response == .OK, let output = panel.url else { return }
            let saveAsMP3 = checkBox.state == .on
            withRecorder { $0.exportStarted() }
            self.exporting = true
            Task { @MainActor in
                do {
                    try await RecordingSaver.mixPackage(packageURL, info: info, to: output, saveAsMP3: saveAsMP3, replacing: true, audioQuality: AppSettings.audioQuality.rawValue,
                                                         levelVoices: levelVoices)
                    UserNotice.showNotification(.finished, title: "Recording Exported", body: String(format: "File saved to: %@", output.path), id: "holdfast.completed.\(UUID().uuidString)")
                } catch {
                    UserNotice.reportFailure(title: "Export Failed", message: error.localizedDescription)
                }
                self.exporting = false
                RecorderController.shared.exportEnded()
            }
        }
    }

    /// The panel stays open with what was typed and chosen in it; only the extension of the name changes
    @objc private func exportFormatChanged(_ checkBox: NSButton) {
        guard let panel = exportPanel else { return }
        let ending = checkBox.state == .on ? "mp3" : exportEnding
        panel.allowedContentTypes = UTType(filenameExtension: ending).map { [$0] } ?? []
        // Only an extension of the export goes: the time in a recording's name has dots too
        var name = panel.nameFieldStringValue
        if let old = [exportEnding, "mp3"].first(where: { name.lowercased().hasSuffix("." + $0) }) { name.removeLast(old.count + 1) }
        panel.nameFieldStringValue = name + "." + ending
    }
    
    private func updateSysVol() {
        playerNode1.volume = sysVol * levels.system
    }
    
    private func updateMicVol() {
        playerNode2.volume = micVol * levels.microphone
    }
}

extension UTType {
    static let qma = UTType(exportedAs: (Bundle.main.bundleIdentifier ?? "Holdfast") + ".qma")
    /// The same package as QuickRecorder declares it. With QuickRecorder installed, LaunchServices gives a .qma
    /// that type, which Holdfast reads as its own.
    static let quickRecorderQma = UTType(importedAs: "com.lihaoyun6.QuickRecorder.qma", conformingTo: .package)
}
