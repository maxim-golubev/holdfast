//
//  Trimmer.swift
//  Holdfast
//

import SwiftUI
import AVKit

/// The trimmer of one video: the player, its trimming controls, and the export of the clip
class TrimmerModel: ObservableObject {
    @Published var playerView: AVPlayerView
    var asset: AVAsset?
    var fileUrl: URL?
    var playerItem: AVPlayerItem?
    weak var nsWindow: NSWindow?
    private var statusObservation: NSKeyValueObservation?
    private var canTrimObservation: NSKeyValueObservation?
    private var trimmingStarted = false
    /// Set if the item fails to load before `WindowAccessor` attaches the window
    private var closeWhenOpened = false
    
    init() {
        self.playerView = AVPlayerView()
        self.playerView.player = AVPlayer()
    }

    func attachWindow(_ window: NSWindow?) {
        nsWindow = window
        if closeWhenOpened {
            closeWhenOpened = false
            window?.close()
        }
    }
    
    func loadVideo(fromUrl: URL) {
        fileUrl = fromUrl
        closeWhenOpened = false
        trimmingStarted = false
        asset = AVURLAsset(url: fromUrl)
        guard let asset = asset else { return }
        // Loading again must not leave the observers of the item before
        removeObservers()
        let playerItem = AVPlayerItem(asset: asset)
        self.playerItem = playerItem
        playerView.player?.replaceCurrentItem(with: playerItem)
        playerView.controlsStyle = .inline
        
        statusObservation = playerItem.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            DispatchQueue.main.async { self?.updateTrimmingState(for: item) }
        }
        canTrimObservation = playerView.observe(\.canBeginTrimming, options: [.initial, .new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self, let item = self.playerItem else { return }
                self.updateTrimmingState(for: item)
            }
        }
    }
    
    /// Takes the KVO observations off the current item and player view. Safe to call more than once.
    private func removeObservers() {
        statusObservation?.invalidate()
        statusObservation = nil
        canTrimObservation?.invalidate()
        canTrimObservation = nil
    }
    
    deinit { removeObservers() }

    private func updateTrimmingState(for playerItem: AVPlayerItem) {
        guard playerItem === self.playerItem, !trimmingStarted else { return }
        if playerItem.status == .failed {
            // Nothing to trim: the window would stay black without a word
            removeObservers()
            let name = fileUrl?.lastPathComponent ?? "The file"
            UserNotice.showAlertLater(title: "Recording Not Opened", message: String(format: "%@ cannot be opened in the trimmer: %@", name, playerItem.error?.localizedDescription ?? "Unknown error"))
            if let window = nsWindow {
                window.close()
            } else {
                closeWhenOpened = true
            }
            return
        }
        if playerItem.status == .readyToPlay && playerView.canBeginTrimming {
            trimmingStarted = true
            removeObservers()
            playerView.beginTrimming { [weak self] result in
                guard let self else { return }
                // Read before the window goes, which takes the player down; the clip is exported after it
                // and reported either way
                let duration = playerItem.duration
                let start = playerItem.reversePlaybackEndTime.isNumeric ? playerItem.reversePlaybackEndTime : .zero
                let end = playerItem.forwardPlaybackEndTime.isNumeric ? playerItem.forwardPlaybackEndTime : (duration.isNumeric ? duration : start)
                let clampedStart = start < .zero ? .zero : start
                let clampedEnd = end < clampedStart ? clampedStart : end
                let timeRange = CMTimeRangeFromTimeToTime(start: clampedStart, end: clampedEnd)
                let fileUrl = self.fileUrl, asset = self.asset
                self.nsWindow?.close()
                guard result == .okButton, let fileUrl, let asset else { return }
                TrimmerModel.exportClip(of: asset, from: fileUrl, timeRange: timeRange)
            }
        }
    }
    
    /// Whether a clip of `url` can be exported: the trimmer writes MOV and MP4 only
    static func canTrim(_ url: URL) -> Bool {
        return [VideoFormat.mov.rawValue, VideoFormat.mp4.rawValue].contains(url.pathExtension.lowercased())
    }

    /// Writes the trimmed part next to the recording as "<name> (trimmed <date>).<ext>", untouched (passthrough),
    /// and says whether it worked. The recording itself is never changed.
    private static func exportClip(of asset: AVAsset, from fileUrl: URL, timeRange: CMTimeRange) {
        let fileEnding = fileUrl.pathExtension.lowercased()
        guard canTrim(fileUrl) else {
            // An export needs a file type, and only these two are written
            UserNotice.showAlertLater(title: "Clip Not Saved", message: String(format: "Only MOV and MP4 files can be trimmed: %@", fileUrl.lastPathComponent))
            return
        }
        guard RecordingFileStore.hasRoomForCopy(of: fileUrl) else {
            UserNotice.showAlertLater(title: "Clip Not Saved", message: String(format: "Not enough free disk space to write the trimmed clip of %@. The recording itself is unchanged.", fileUrl.lastPathComponent))
            return
        }
        let fileType: AVFileType = fileEnding == VideoFormat.mov.rawValue ? .mov : .mp4
        guard let exportSession = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            UserNotice.showAlertLater(title: "Clip Not Saved", message: String(format: "%@ cannot be trimmed without re-encoding it.", fileUrl.lastPathComponent))
            return
        }
        exportSession.timeRange = timeRange
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.calendar = Calendar(identifier: .gregorian)
        dateFormatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let base = fileUrl.deletingPathExtension().path
        let output = RecordingFileStore.freeURL(base: base, label: "trimmed \(dateFormatter.string(from: Date.now))", ending: fileEnding)
        let staging = RecordingFileStore.stagingURL(for: output)
        do {
            try RecordingFileStore.checkFree(staging: staging)
        } catch {
            UserNotice.showAlertLater(title: "Clip Not Saved", message: String(format: "The trimmed clip of %@ could not be written: %@ The recording itself is unchanged.", fileUrl.lastPathComponent, error.localizedDescription))
            return
        }
        // Quitting waits for it: a clip cut off halfway would not open
        withRecorder { $0.exportStarted() }
        Task { @MainActor in
            do {
                try await exportSession.export(to: staging, as: fileType)
                try RecordingFileStore.publish(staging, as: output, replacing: false)
                UserNotice.showNotification(.finished, title: "Clip Saved", body: String(format: "File saved to: %@", output.path), id: "holdfast.completed.\(UUID().uuidString)")
            } catch {
                try? FileManager.default.removeItem(at: staging)
                UserNotice.showAlertLater(title: "Clip Not Saved", message: String(format: "The trimmed clip of %@ could not be written: %@ The recording itself is unchanged.", fileUrl.lastPathComponent, error.localizedDescription))
            }
            RecorderController.shared.exportEnded()
        }
    }
    
    func cleanup() {
        removeObservers()
        playerView.player?.pause()
        playerView.player?.replaceCurrentItem(with: nil)
        playerView.player = nil
        playerItem = nil
        asset = nil
        nsWindow = nil
    }
}

struct TrimmerPlayerView: NSViewRepresentable {
    typealias NSViewType = AVPlayerView

    var playerView: AVPlayerView

    func makeNSView(context: Context) -> AVPlayerView {
        return playerView
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {}

}

struct VideoTrimmerView: View {
    /// The size its window opens with; the player takes whatever it is given. Open it with `AppDelegate.openTrimmer`.
    static let windowSize = NSSize(width: 780, height: 555)
    let videoURL: URL
    @StateObject var playerViewModel: TrimmerModel = .init()

    var body: some View {
        VStack {
            HStack {
                Image(systemName: "timeline.selection")
                    .font(.system(size: 13, weight: .bold))
                    .offset(y: 0.5)
                Text(videoURL.lastPathComponent)
                    .font(.system(size: 13, weight: .bold))
            }
            ZStack {
                TrimmerPlayerView(playerView: playerViewModel.playerView)
                    .onAppear { playerViewModel.loadVideo(fromUrl: videoURL) }
                    .padding(4)
                    .background(
                        Rectangle()
                            .foregroundStyle(.black)
                            .cornerRadius(5)
                    )
            }.padding([.bottom, .leading, .trailing])
        }
        .padding(.top, -22)
        .background(WindowAccessor(onWindowOpen: { window in
            window?.styleMask.insert(.resizable)
            playerViewModel.attachWindow(window)
        }, onWindowClose: {
            playerViewModel.cleanup()
        }))
    }
}
