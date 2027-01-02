import Foundation
import AVFoundation
import MediaPlayer
import Combine

/// 转写页播放器：边听原音频边看逐字稿，支持倍速、二分定位高亮、自动跳过静音段与锁屏媒体控制。
@MainActor
final class AudioPlayerService: NSObject, ObservableObject {
    struct SpeechRange: Equatable {
        let start: TimeInterval
        let end: TimeInterval
    }

    @Published var isPlaying = false
    @Published var currentTime: TimeInterval = 0
    @Published var duration: TimeInterval = 0
    @Published var loadError: String?
    @Published var skipSilence = true
    @Published var playbackRate: Float = 1.0
    @Published var activeSegmentID: UUID?
    @Published private(set) var speechRanges: [SpeechRange] = []

    var isScrubbing = false

    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var loadedURL: URL?
    private var nowPlayingTitle: String = "闻声录音"
    private var remoteCommandsConfigured = false
    private var trackedSegments: [(id: UUID, startTime: TimeInterval)] = []

    var hasAudio: Bool { player != nil }

    func load(url: URL?, title: String = "闻声录音") {
        nowPlayingTitle = title
        guard let url, FileManager.default.fileExists(atPath: url.path) else {
            player = nil
            loadedURL = nil
            duration = 0
            currentTime = 0
            isPlaying = false
            loadError = nil
            activeSegmentID = nil
            return
        }
        if loadedURL == url, player != nil {
            updateNowPlayingInfo()
            return
        }
        stopTimer()
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.enableRate = true
            p.rate = playbackRate
            p.prepareToPlay()
            player = p
            loadedURL = url
            duration = p.duration
            currentTime = 0
            isPlaying = false
            loadError = nil
            updateActiveSegment(for: 0)
            setupRemoteCommandsIfNeeded()
            updateNowPlayingInfo()
        } catch {
            player = nil
            loadedURL = nil
            loadError = "原音频打不开：\(error.localizedDescription)"
        }
    }

    func setRate(_ rate: Float) {
        playbackRate = rate
        player?.rate = rate
        updateNowPlayingInfo()
    }

    /// 一次性预处理排序后的段时间戳与人声区间，避免每次播放刷新重复排序数千条 SwiftData 对象。
    func configureTranscriptData(sortedSegments: [TranscriptSegment], fallbackDuration: TimeInterval) {
        trackedSegments = sortedSegments.map { ($0.id, $0.startTime) }
        updateSpeechRanges(from: sortedSegments, fallbackDuration: fallbackDuration)
        updateActiveSegment(for: currentTime)
    }

    func updateSpeechRanges(from segments: [TranscriptSegment], fallbackDuration: TimeInterval) {
        let total = max(duration, fallbackDuration)
        var merged: [SpeechRange] = []
        merged.reserveCapacity(min(segments.count, 512))

        for seg in segments {
            let trimmed = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !trimmed.hasPrefix("（未识别到语音）"),
                  !trimmed.hasPrefix("转写失败："),
                  !trimmed.hasPrefix("（备用引擎）") else {
                continue
            }
            let start = max(0, seg.startTime - 0.15)
            let rawEnd = max(seg.endTime, seg.startTime + 0.4) + 0.25
            let end = total > 0 ? min(total, rawEnd) : rawEnd
            guard end > start else { continue }

            if let last = merged.last, start - last.end <= 0.8 {
                merged[merged.count - 1] = SpeechRange(start: last.start, end: max(last.end, end))
            } else {
                merged.append(SpeechRange(start: start, end: end))
            }
        }
        speechRanges = merged
    }

    func toggle() {
        guard let player else { return }
        if player.isPlaying {
            player.pause()
            isPlaying = false
            stopTimer()
            updateNowPlayingInfo()
        } else {
            if player.currentTime >= player.duration - 0.05 {
                player.currentTime = 0
                currentTime = 0
            }
            jumpPastSilenceIfNeeded()
            player.rate = playbackRate
            player.play()
            isPlaying = true
            startTimer()
            updateNowPlayingInfo()
        }
    }

    func play(from time: TimeInterval) {
        guard let player else { return }
        seek(to: time)
        if !player.isPlaying {
            player.rate = playbackRate
            player.play()
            isPlaying = true
            startTimer()
        }
        updateNowPlayingInfo()
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        let clamped = min(max(time, 0), max(player.duration, 0))
        player.currentTime = clamped
        currentTime = clamped
        updateActiveSegment(for: clamped)
        updateNowPlayingInfo()
    }

    func stop() {
        player?.pause()
        isPlaying = false
        stopTimer()
        clearNowPlayingInfo()
    }

    /// 二分查找当前时间命中的段落，O(log N) 仅在切换段落时触发 UI 高亮刷新。
    private func updateActiveSegment(for time: TimeInterval) {
        guard hasAudio, !trackedSegments.isEmpty else {
            if activeSegmentID != nil { activeSegmentID = nil }
            return
        }
        var lo = 0
        var hi = trackedSegments.count - 1
        var matchIndex: Int?
        while lo <= hi {
            let mid = (lo + hi) >> 1
            if trackedSegments[mid].startTime <= time {
                matchIndex = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        let nextID = matchIndex.map { trackedSegments[$0].id }
        if activeSegmentID != nextID {
            activeSegmentID = nextID
        }
    }

    private func jumpPastSilenceIfNeeded() {
        guard skipSilence, !speechRanges.isEmpty, !isScrubbing, let player else { return }
        let t = player.currentTime
        if speechRanges.contains(where: { t >= $0.start - 0.02 && t <= $0.end + 0.02 }) {
            return
        }
        if let next = speechRanges.first(where: { $0.start > t }) {
            player.currentTime = next.start
            currentTime = next.start
            updateActiveSegment(for: next.start)
            updateNowPlayingInfo()
        } else {
            player.pause()
            isPlaying = false
            currentTime = player.duration
            stopTimer()
            updateNowPlayingInfo()
        }
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            let service = self
            Task { @MainActor in
                guard let service, let player = service.player else { return }
                let now = player.currentTime
                if !service.isScrubbing, abs(service.currentTime - now) >= 0.06 {
                    service.currentTime = now
                }
                service.updateActiveSegment(for: now)
                if !player.isPlaying {
                    service.isPlaying = false
                    service.stopTimer()
                    service.updateNowPlayingInfo()
                    return
                }
                service.jumpPastSilenceIfNeeded()
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func setupRemoteCommandsIfNeeded() {
        guard !remoteCommandsConfigured else { return }
        remoteCommandsConfigured = true
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            let service = self
            Task { @MainActor in
                guard let service, service.hasAudio, !service.isPlaying else { return }
                service.toggle()
            }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            let service = self
            Task { @MainActor in
                guard let service, service.hasAudio, service.isPlaying else { return }
                service.toggle()
            }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            let service = self
            Task { @MainActor in
                guard let service, service.hasAudio else { return }
                service.toggle()
            }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let target = posEvent.positionTime
            let service = self
            Task { @MainActor in
                service?.seek(to: target)
            }
            return .success
        }
    }

    private func updateNowPlayingInfo() {
        guard let player else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: nowPlayingTitle,
            MPMediaItemPropertyPlaybackDuration: player.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: player.currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? playbackRate : 0.0
        ]
    }

    private func clearNowPlayingInfo() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }
}

extension AudioPlayerService: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isPlaying = false
            self.currentTime = self.duration
            self.stopTimer()
            self.updateNowPlayingInfo()
        }
    }
}
