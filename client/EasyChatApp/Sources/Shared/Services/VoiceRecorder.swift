import AVFoundation
import Foundation

/// 跨平台（iOS / macOS）语音录制与播放控制器。
@MainActor
@Observable
public final class VoiceRecorder: NSObject {
    public private(set) var isRecording = false
    public private(set) var recordingDuration: TimeInterval = 0
    public private(set) var playingMessageID: String?

    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var recordingURL: URL?
    private var timer: Timer?
    private var startTime: Date?

    public override init() {
        super.init()
    }

    public func startRecording() throws {
        guard !isRecording else { return }
        player?.stop()
        player = nil
        playingMessageID = nil
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        try session.setActive(true)
        #endif

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("easychat-voice-\(UUID().uuidString).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
        ]
        recordingURL = url
        do {
            let rec = try AVAudioRecorder(url: url, settings: settings)
            recorder = rec
            guard rec.record() else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            cancelRecording()
            throw error
        }
        startTime = Date()
        recordingDuration = 0
        isRecording = true

        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let startTime = self.startTime else { return }
                self.recordingDuration = Date().timeIntervalSince(startTime)
            }
        }
    }

    public func stopRecording() -> (data: Data, duration: TimeInterval)? {
        defer { cancelRecording() }
        guard recorder?.isRecording == true else { return nil }
        recorder?.stop()
        recorder = nil
        guard let url = recordingURL, let data = try? Data(contentsOf: url), !data.isEmpty else {
            return nil
        }
        return (data, max(1, recordingDuration))
    }

    public func cancelRecording() {
        timer?.invalidate()
        timer = nil
        startTime = nil
        recorder?.stop()
        recorder = nil
        isRecording = false
        recordingDuration = 0
        if let url = recordingURL {
            try? FileManager.default.removeItem(at: url)
            recordingURL = nil
        }
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    public func togglePlayback(messageID: String, data: Data) {
        guard !isRecording else { return }
        if playingMessageID == messageID {
            player?.stop()
            player = nil
            playingMessageID = nil
            return
        }
        do {
            #if os(iOS)
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
            #endif
            let audioPlayer = try AVAudioPlayer(data: data)
            audioPlayer.delegate = self
            audioPlayer.play()
            player = audioPlayer
            playingMessageID = messageID
        } catch {
            playingMessageID = nil
        }
    }
}

extension VoiceRecorder: AVAudioPlayerDelegate {
    nonisolated public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.playingMessageID = nil
            self.player = nil
        }
    }
}
