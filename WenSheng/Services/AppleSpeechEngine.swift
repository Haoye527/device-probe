import Foundation
import AVFoundation
import Speech

/// 苹果系统语音识别引擎（SFSpeechRecognizer）：
/// 优先使用端侧离线模型（requiresOnDeviceRecognition）并开启系统自动标点（addsPunctuation），
/// 按 45 秒分片流式送入，突破单次识别时长限制，中文识别准确率显著高于轻量 INT4 模型。
final class AppleSpeechEngine {
    static let shared = AppleSpeechEngine()
    private init() {}

    func transcribe(audioURL: URL, languageCode: String) async throws -> (segments: [TranscriptSegment], detectedLanguage: String?) {
        let granted = await requestPermission()
        guard granted else {
            throw NSError(domain: "AppleSpeech", code: 403,
                          userInfo: [NSLocalizedDescriptionKey: "未授予系统「语音识别」权限，请在 iPhone 设置 → 闻声中开启，或切回 TinyASR 引擎"])
        }

        let resolved = resolveLocaleIdentifier(for: languageCode)
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: resolved.locale)) else {
            throw NSError(domain: "AppleSpeech", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "系统不支持该语种识别：\(resolved.locale)"])
        }
        guard recognizer.isAvailable else {
            throw NSError(domain: "AppleSpeech", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "系统语音识别服务当前不可用，请检查网络或下载系统离线听写包"])
        }

        guard let reader = TinyASRBridge.PCMWindowReader(url: audioURL) else {
            throw NSError(domain: "AppleSpeech", code: -3,
                          userInfo: [NSLocalizedDescriptionKey: "音频解码为空，无法转写"])
        }

        let chunkSamples = 45 * 16000
        var wordTokens: [TinyASRBridge.ASRWordToken] = []
        var totalSamples = 0

        while let rawSlice = await Task.detached(priority: .userInitiated, operation: {
            reader.nextWindow(maxSamples: chunkSamples)
        }).value {
            var slice = rawSlice
            let timeOffset = Double(totalSamples) / 16000.0
            totalSamples += slice.count
            TinyASRBridge.enhanceSpeechPCM(&slice, maxGain: 4.5)

            let chunkTokens = try await recognizeChunk(
                samples: slice,
                timeOffset: timeOffset,
                recognizer: recognizer,
                preferOnDevice: recognizer.supportsOnDeviceRecognition
            )
            wordTokens.append(contentsOf: chunkTokens)
        }

        guard totalSamples > 0 else {
            throw NSError(domain: "AppleSpeech", code: -3,
                          userInfo: [NSLocalizedDescriptionKey: "音频解码为空，无法转写"])
        }
        let totalDuration = Double(totalSamples) / 16000.0

        let grouped = TinyASRBridge.groupWords(wordTokens)
        if grouped.isEmpty {
            return ([TranscriptSegment(startTime: 0, endTime: totalDuration, text: "（未识别到语音）")], resolved.normalizedCode)
        }
        return (grouped.map { TranscriptSegment(startTime: $0.start, endTime: $0.end, text: $0.text) }, resolved.normalizedCode)
    }

    private func recognizeChunk(
        samples: [Float],
        timeOffset: Double,
        recognizer: SFSpeechRecognizer,
        preferOnDevice: Bool
    ) async throws -> [TinyASRBridge.ASRWordToken] {
        do {
            return try await runRecognitionTask(
                samples: samples,
                timeOffset: timeOffset,
                recognizer: recognizer,
                onDeviceOnly: preferOnDevice
            )
        } catch {
            // 若本地离线听写包尚未就绪导致端侧任务报错，回退允许系统请求服务端一次
            if preferOnDevice {
                return try await runRecognitionTask(
                    samples: samples,
                    timeOffset: timeOffset,
                    recognizer: recognizer,
                    onDeviceOnly: false
                )
            }
            throw error
        }
    }

    private func runRecognitionTask(
        samples: [Float],
        timeOffset: Double,
        recognizer: SFSpeechRecognizer,
        onDeviceOnly: Bool
    ) async throws -> [TinyASRBridge.ASRWordToken] {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false) else {
            return []
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        if onDeviceOnly {
            request.requiresOnDeviceRecognition = true
        }

        // 4096 帧分批喂入音频缓冲
        var pos = 0
        while pos < samples.count {
            let count = min(4096, samples.count - pos)
            if let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) {
                buffer.frameLength = AVAudioFrameCount(count)
                if let dst = buffer.floatChannelData?[0] {
                    samples[pos..<(pos + count)].withUnsafeBufferPointer { src in
                        if let base = src.baseAddress {
                            dst.update(from: base, count: count)
                        }
                    }
                }
                request.append(buffer)
            }
            pos += count
        }
        request.endAudio()

        return try await withCheckedThrowingContinuation { continuation in
            // 完成标记与识别任务都放进带锁盒子：回调在系统队列执行，
            // 不捕获修改局部 var，任务引用保留到完成才释放，避免被提前取消。
            let state = RecognitionState()

            func complete(_ result: Result<[TinyASRBridge.ASRWordToken], Error>) {
                guard state.claimFinish() else { return }
                continuation.resume(with: result)
            }

            let task = recognizer.recognitionTask(with: request) { result, error in
                if let error {
                    // 静音段无语音时 Apple Speech 会报 1110 / "No speech detected"，视作空段而非失败
                    let nsErr = error as NSError
                    if nsErr.code == 1110 || nsErr.localizedDescription.localizedCaseInsensitiveContains("no speech") {
                        complete(.success([]))
                    } else {
                        complete(.failure(error))
                    }
                    return
                }
                if let result, result.isFinal {
                    let tokens = result.bestTranscription.segments.map { seg in
                        TinyASRBridge.ASRWordToken(
                            text: seg.substring,
                            start: timeOffset + seg.timestamp,
                            end: timeOffset + seg.timestamp + max(seg.duration, 0.1),
                            join: false
                        )
                    }
                    complete(.success(tokens))
                }
            }
            state.retain(task)
        }
    }

    /// 识别任务的线程安全状态盒：只允许完成一次，并持有任务引用到完成。
    private final class RecognitionState: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private var task: SFSpeechRecognitionTask?

        func retain(_ task: SFSpeechRecognitionTask) {
            lock.lock()
            defer { lock.unlock() }
            if finished {
                task.cancel()
            } else {
                self.task = task
            }
        }

        /// 第一次调用返回 true 并释放任务引用，之后返回 false。
        func claimFinish() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if finished { return false }
            finished = true
            task = nil
            return true
        }
    }

    private func requestPermission() async -> Bool {
        let current = SFSpeechRecognizer.authorizationStatus()
        if current == .authorized { return true }
        if current == .denied || current == .restricted { return false }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    private func resolveLocaleIdentifier(for code: String) -> (locale: String, normalizedCode: String?) {
        switch code.lowercased() {
        case "auto", "zh", "zh-hans", "zh-cn", "cmn":
            return ("zh-CN", "zh-Hans")
        case "zh-hant", "zh-tw", "zh-hk":
            return ("zh-TW", "zh-Hant")
        case "yue":
            return ("yue-CN", "yue")
        case "en":
            return ("en-US", "en")
        case "ja", "ja-hira", "ja-kana":
            return ("ja-JP", "ja")
        case "ko":
            return ("ko-KR", "ko")
        case "fr":
            return ("fr-FR", "fr")
        case "de":
            return ("de-DE", "de")
        case "es":
            return ("es-ES", "es")
        case "it":
            return ("it-IT", "it")
        case "pt":
            return ("pt-BR", "pt")
        case "ru":
            return ("ru-RU", "ru")
        default:
            return (code, nil)
        }
    }
}
