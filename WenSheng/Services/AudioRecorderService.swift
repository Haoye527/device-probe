import Foundation
import AVFoundation
import Combine

@MainActor
final class AudioRecorderService: ObservableObject {
    @Published var isRecording = false
    @Published var isPaused = false
    @Published var elapsedTime: TimeInterval = 0
    @Published var isVoiceDetected = false
    @Published var currentLevel: Float = 0
    @Published var waveformHistory: [Float] = []
    @Published var liveBookmarks: [TimeInterval] = []
    @Published var interruptionError: String?
    @Published private(set) var recordingStartDate: Date?

    /// 录音时把 16kHz 单声道 float 分块回调出去（实时转写预览用）。
    /// 在音频 tap 线程调用，接收方自己切队列，别阻塞。
    var onPCM16k: (([Float]) -> Void)?

    private var audioEngine: AVAudioEngine?
    private var audioFile: AVAudioFile?
    private var fileFormatConverter: AVAudioConverter?
    private var pcmConverter: AVAudioConverter?
    private var timer: Timer?
    private var currentFileName: String?
    private var startedAtDate: Date?

    private var fullWaveformSamples: [Float] = []
    private var tapSampleAccumulator: [Float] = []
    private var interruptionObserver: NSObjectProtocol?
    private var configChangeObserver: NSObjectProtocol?

    var recordingsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func startRecording() throws {
        cleanupObservers()
        interruptionError = nil

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth])
        try session.setActive(true)

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)

        let fileName = "WS_\(Int(Date().timeIntervalSince1970))_\(UUID().uuidString.prefix(6)).caf"
        let fileURL = recordingsDirectory.appendingPathComponent(fileName)
        let file = try AVAudioFile(forWriting: fileURL, settings: format.settings)

        self.audioFile = file
        self.fileFormatConverter = nil
        self.currentFileName = fileName
        let now = Date()
        self.startedAtDate = now
        self.recordingStartDate = now
        self.elapsedTime = 0
        self.waveformHistory = []
        self.fullWaveformSamples = []
        self.tapSampleAccumulator = []
        self.liveBookmarks = []

        installAudioTap(on: engine, format: format)

        engine.prepare()
        try engine.start()
        self.audioEngine = engine
        self.isRecording = true
        self.isPaused = false

        registerSessionObservers()
        startTimer()
    }

    private func installAudioTap(on engine: AVAudioEngine, format: AVAudioFormat) {
        let inputNode = engine.inputNode
        inputNode.removeTap(onBus: 0)

        if let target16k = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false) {
            self.pcmConverter = AVAudioConverter(from: format, to: target16k)
        } else {
            self.pcmConverter = nil
        }

        if let file = self.audioFile, file.processingFormat != format {
            self.fileFormatConverter = AVAudioConverter(from: format, to: file.processingFormat)
        } else {
            self.fileFormatConverter = nil
        }

        // tap 在音频线程回调：把要用的对象先绑成不可变局部常量，
        // 不在 tap 线程读写 @MainActor 隔离的属性，计数器用带锁的盒子。
        let tapFile = self.audioFile
        let tapFileConverter = self.fileFormatConverter
        let tapPCMConverter = self.pcmConverter
        let tapHandler = self.onPCM16k
        let tapCounter = TapCounter()
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            let rms = Self.calculateRMS(buffer: buffer)
            let voiceActive = rms > 0.015
            let level = min(max(rms * 8, 0.05), 1.0)

            // 写入文件（若中途蓝牙等切换导致格式变化，自动转成文件初始格式避免崩溃）
            if let file = tapFile {
                if let fileConv = tapFileConverter,
                   let converted = Self.convertBuffer(buffer, using: fileConv) {
                    try? file.write(from: converted)
                } else if buffer.format == file.processingFormat {
                    try? file.write(from: buffer)
                }
            }

            // 同一份音频转 16kHz 单声道喂实时转写。
            if let handler = tapHandler,
               let converter = tapPCMConverter,
               let out = Self.convertBuffer(buffer, using: converter),
               out.frameLength > 0,
               let ptr = out.floatChannelData?[0] {
                handler(Array(UnsafeBufferPointer(start: ptr, count: Int(out.frameLength))))
            }

            let count = tapCounter.next()
            if count % 2 == 0 || count == 1 {
                let service = self
                Task { @MainActor in
                    guard let service, service.isRecording, !service.isPaused else { return }
                    service.currentLevel = level
                    service.isVoiceDetected = voiceActive
                    if service.waveformHistory.count > 120 {
                        service.waveformHistory.removeFirst()
                    }
                    service.waveformHistory.append(level)
                    service.appendFullWaveformSample(level)
                }
            }
        }
    }

    /// 音频 tap 线程用的带锁计数器，避免闭包捕获并修改局部 var。
    private final class TapCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int {
            lock.lock()
            defer { lock.unlock() }
            value += 1
            return value
        }
    }

    /// AVAudioConverter 输入闭包用的带锁一次性标记。
    private final class FeedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var fed = false
        /// 第一次调用返回 true，之后返回 false。
        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if fed { return false }
            fed = true
            return true
        }
    }

    private nonisolated static func convertBuffer(_ buffer: AVAudioPCMBuffer, using converter: AVAudioConverter) -> AVAudioPCMBuffer? {
        let ratio = converter.outputFormat.sampleRate / max(buffer.format.sampleRate, 1)
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else { return nil }
        let feedFlag = FeedFlag()
        var convError: NSError?
        converter.convert(to: out, error: &convError) { _, status in
            if !feedFlag.claim() {
                status.pointee = .noDataNow
                return nil
            }
            status.pointee = .haveData
            return buffer
        }
        return out
    }

    func pauseRecording() {
        guard isRecording, !isPaused else { return }
        audioEngine?.pause()
        isPaused = true
        isVoiceDetected = false
        currentLevel = 0.05
    }

    func resumeRecording() {
        guard isRecording, isPaused else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            try audioEngine?.start()
            isPaused = false
            interruptionError = nil
        } catch {
            interruptionError = "恢复录音失败：\(error.localizedDescription)"
        }
    }

    func addBookmark() {
        guard isRecording else { return }
        liveBookmarks.append(elapsedTime)
    }

    func stopRecording() -> (fileName: String, duration: TimeInterval, waveform: [Float], bookmarks: [TimeInterval], startedAt: Date)? {
        timer?.invalidate()
        timer = nil
        cleanupObservers()
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil
        audioFile = nil
        fileFormatConverter = nil
        pcmConverter = nil
        onPCM16k = nil
        isRecording = false
        isPaused = false

        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        let startedAt = startedAtDate ?? Date().addingTimeInterval(-elapsedTime)
        startedAtDate = nil
        recordingStartDate = nil

        guard let fileName = currentFileName else { return nil }
        currentFileName = nil
        let waveform = fullWaveformSamples.isEmpty ? waveformHistory : fullWaveformSamples
        return (fileName, elapsedTime, waveform, liveBookmarks, startedAt)
    }

    /// 取消录音时同步清理尚未入库的临时音频文件，避免磁盘泄漏。
    func cancelRecording() {
        if let result = stopRecording() {
            let url = recordingsDirectory.appendingPathComponent(result.fileName)
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// 扫描 Recordings 目录，自动找回因断电或强退未能入库的录音文件（防止 2 小时录音丢失）。
    func discoverOrphanedAudioFiles(excluding knownFileNames: Set<String>) async -> [(fileName: String, createdAt: Date, duration: TimeInterval, waveform: [Float])] {
        let dir = recordingsDirectory
        let activeName = currentFileName
        let candidates: [(url: URL, createdAt: Date)] = await Task.detached(priority: .utility) {
            let exts = Set(["caf", "m4a", "mp3", "wav", "aac", "aiff"])
            guard let urls = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey, .creationDateKey],
                options: [.skipsHiddenFiles]
            ) else { return [] }

            var found: [(url: URL, createdAt: Date)] = []
            for url in urls {
                let name = url.lastPathComponent
                guard exts.contains(url.pathExtension.lowercased()),
                      !knownFileNames.contains(name),
                      name != activeName else { continue }
                let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey])
                let size = vals?.fileSize ?? 0
                guard size > 4096 else { continue }
                found.append((url, vals?.creationDate ?? Date()))
            }
            return found
        }.value

        var results: [(fileName: String, createdAt: Date, duration: TimeInterval, waveform: [Float])] = []
        for item in candidates {
            let asset = AVURLAsset(url: item.url)
            let cmDuration = try? await asset.load(.duration)
            var duration = cmDuration.map { CMTimeGetSeconds($0) } ?? 0
            if !duration.isFinite || duration <= 0 {
                if let file = try? AVAudioFile(forReading: item.url) {
                    duration = Double(file.length) / max(file.processingFormat.sampleRate, 1)
                } else {
                    duration = 0
                }
            }
            let waveform = await Task.detached(priority: .utility) {
                TinyASRBridge.extractWaveformPreview(url: item.url)
            }.value
            results.append((item.url.lastPathComponent, item.createdAt, duration.isFinite ? duration : 0, waveform))
        }
        return results
    }

    /// 将无损大体积 .caf 压缩为 AAC .m4a（体积约缩小 90%），压缩成功后再删除原 .caf。
    nonisolated static func compressCAFToM4A(at sourceURL: URL) async -> URL? {
        guard sourceURL.pathExtension.lowercased() == "caf",
              FileManager.default.fileExists(atPath: sourceURL.path) else {
            return nil
        }
        let destURL = sourceURL.deletingPathExtension().appendingPathExtension("m4a")
        try? FileManager.default.removeItem(at: destURL)

        let asset = AVURLAsset(url: sourceURL)
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            return nil
        }
        exporter.outputURL = destURL
        exporter.outputFileType = .m4a
        exporter.shouldOptimizeForNetworkUse = true

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            exporter.exportAsynchronously {
                cont.resume()
            }
        }
        guard exporter.status == .completed,
              let size = (try? FileManager.default.attributesOfItem(atPath: destURL.path)[.size] as? NSNumber)?.int64Value,
              size > 0 else {
            try? FileManager.default.removeItem(at: destURL)
            return nil
        }
        try? FileManager.default.removeItem(at: sourceURL)
        return destURL
    }

    /// 支持从「文件」App（含 iCloud 协同文件）以及第三方 App「分享 / 用其他应用打开」导入 m4a / mp3 / wav / caf / 视频音轨。
    func importAudio(from sourceURL: URL) async throws -> (fileName: String, duration: TimeInterval, waveform: [Float]) {
        let destDir = recordingsDirectory
        let ext = sourceURL.pathExtension.isEmpty ? "m4a" : sourceURL.pathExtension
        let fileName = "IMP_\(Int(Date().timeIntervalSince1970))_\(UUID().uuidString.prefix(6)).\(ext)"
        let destURL = destDir.appendingPathComponent(fileName)

        try await Task.detached(priority: .userInitiated) {
            let accessed = sourceURL.startAccessingSecurityScopedResource()
            defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

            var coordError: NSError?
            var copyError: Error?
            let coordinator = NSFileCoordinator()
            coordinator.coordinate(readingItemAt: sourceURL, options: .withoutChanges, error: &coordError) { coordinatedURL in
                do {
                    if FileManager.default.fileExists(atPath: destURL.path) {
                        try FileManager.default.removeItem(at: destURL)
                    }
                    try FileManager.default.copyItem(at: coordinatedURL, to: destURL)
                } catch {
                    copyError = error
                }
            }
            if let coordError {
                if FileManager.default.fileExists(atPath: sourceURL.path) {
                    try FileManager.default.copyItem(at: sourceURL, to: destURL)
                } else {
                    throw coordError
                }
            } else if let copyError {
                throw copyError
            }

            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let inboxPath = docs.appendingPathComponent("Inbox", isDirectory: true).path
            if sourceURL.path.hasPrefix(inboxPath) {
                try? FileManager.default.removeItem(at: sourceURL)
            }
        }.value

        let asset = AVURLAsset(url: destURL)
        let cmDuration = try? await asset.load(.duration)
        var duration = cmDuration.map { CMTimeGetSeconds($0) } ?? 0
        if !duration.isFinite || duration <= 0 {
            if let file = try? AVAudioFile(forReading: destURL) {
                duration = Double(file.length) / max(file.processingFormat.sampleRate, 1)
            } else {
                duration = 0
            }
        }
        let waveform = await Task.detached(priority: .utility) {
            TinyASRBridge.extractWaveformPreview(url: destURL)
        }.value
        return (fileName, duration.isFinite ? duration : 0, waveform)
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            let service = self
            Task { @MainActor in
                guard let service, service.isRecording, !service.isPaused else { return }
                service.elapsedTime += 0.5
            }
        }
    }

    private func appendFullWaveformSample(_ level: Float) {
        tapSampleAccumulator.append(level)
        if tapSampleAccumulator.count >= 4 {
            let avg = tapSampleAccumulator.reduce(0, +) / Float(tapSampleAccumulator.count)
            tapSampleAccumulator.removeAll(keepingCapacity: true)
            fullWaveformSamples.append(avg)
            if fullWaveformSamples.count > 1200 {
                var compacted: [Float] = []
                compacted.reserveCapacity(fullWaveformSamples.count / 2)
                for i in stride(from: 0, to: fullWaveformSamples.count - 1, by: 2) {
                    compacted.append((fullWaveformSamples[i] + fullWaveformSamples[i + 1]) * 0.5)
                }
                fullWaveformSamples = compacted
            }
        }
    }

    private func registerSessionObservers() {
        let center = NotificationCenter.default
        interruptionObserver = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            guard let userInfo = notification.userInfo,
                  let typeVal = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeVal) else { return }
            let optionsVal = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsVal).contains(.shouldResume)
            let service = self
            Task { @MainActor in
                guard let service, service.isRecording else { return }
                switch type {
                case .began:
                    service.pauseRecording()
                    service.interruptionError = "系统中断（如来电），录音已自动暂停"
                case .ended:
                    if shouldResume {
                        service.resumeRecording()
                    } else {
                        service.interruptionError = "中断结束，请点击「继续」恢复录音"
                    }
                @unknown default:
                    break
                }
            }
        }

        configChangeObserver = center.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: .main
        ) { [weak self] _ in
            let service = self
            Task { @MainActor in
                guard let service, service.isRecording, let engine = service.audioEngine else { return }
                let newFormat = engine.inputNode.outputFormat(forBus: 0)
                service.installAudioTap(on: engine, format: newFormat)
                if !service.isPaused, !engine.isRunning {
                    do {
                        try AVAudioSession.sharedInstance().setActive(true)
                        engine.prepare()
                        try engine.start()
                        service.interruptionError = nil
                    } catch {
                        service.isPaused = true
                        service.interruptionError = "音频设备切换导致录音暂停：\(error.localizedDescription)"
                    }
                }
            }
        }
    }

    private func cleanupObservers() {
        let center = NotificationCenter.default
        if let interruptionObserver {
            center.removeObserver(interruptionObserver)
            self.interruptionObserver = nil
        }
        if let configChangeObserver {
            center.removeObserver(configChangeObserver)
            self.configChangeObserver = nil
        }
    }

    private nonisolated static func calculateRMS(buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData?[0] else { return 0 }
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<frameLength {
            let sample = channelData[i]
            sum += sample * sample
        }
        return sqrt(sum / Float(frameLength))
    }
}
