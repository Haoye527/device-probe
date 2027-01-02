import Foundation
import Combine
import SwiftData
import UIKit

extension Notification.Name {
    static let wenShengLiveFinalizeCompleted = Notification.Name("WenShengLiveFinalizeCompleted")
}

struct TranscriptionFailureBanner: Identifiable, Equatable {
    let id = UUID()
    let recordingID: UUID
    let title: String
    let message: String
}

@MainActor
final class TranscriptionQueueManager: ObservableObject {
    @Published var activeTitle: String?
    @Published var activeStageLabel: String = ""
    @Published var progress: Double = 0
    @Published var missingModel: OfflineModelID?
    @Published var pendingItem: RecordingItem?
    @Published var queuedCount: Int = 0
    @Published var latestFailureBanner: TranscriptionFailureBanner?
    @Published var isDetailViewPresented: Bool = false

    @Published var engineType: ASREngineType {
        didSet { UserDefaults.standard.set(engineType.rawValue, forKey: "asr_engine_type") }
    }
    @Published var highAccuracyBeam: Bool {
        didSet { UserDefaults.standard.set(highAccuracyBeam, forKey: "asr_high_accuracy_beam") }
    }
    @Published var autoAICorrect: Bool {
        didSet { UserDefaults.standard.set(autoAICorrect, forKey: "asr_auto_ai_correct") }
    }
    @Published var qwenBaseURL: String {
        didSet { UserDefaults.standard.set(qwenBaseURL, forKey: "qwen_asr_base_url") }
    }
    @Published var qwenFlashModel: String {
        didSet { UserDefaults.standard.set(qwenFlashModel, forKey: "qwen_asr_flash_model") }
    }
    @Published var qwenFiletransModel: String {
        didSet { UserDefaults.standard.set(qwenFiletransModel, forKey: "qwen_asr_filetrans_model") }
    }
    @Published var qwenEnableITN: Bool {
        didSet { UserDefaults.standard.set(qwenEnableITN, forKey: "qwen_asr_enable_itn") }
    }
    @Published var qwenEnableDiarization: Bool {
        didSet { UserDefaults.standard.set(qwenEnableDiarization, forKey: "qwen_asr_diarization") }
    }
    @Published var qwenFastConcurrentMode: Bool {
        didSet { UserDefaults.standard.set(qwenFastConcurrentMode, forKey: "qwen_asr_fast_concurrent") }
    }
    @Published var qwenConcurrencyPerKey: Int {
        didSet { UserDefaults.standard.set(qwenConcurrencyPerKey, forKey: "qwen_asr_concurrency_per_key") }
    }
    @Published var qwen429AutoFallback: Bool {
        didSet { UserDefaults.standard.set(qwen429AutoFallback, forKey: "qwen_asr_429_auto_fallback") }
    }
    @Published var qwenLongAudioAutoFiletrans: Bool {
        didSet { UserDefaults.standard.set(qwenLongAudioAutoFiletrans, forKey: "qwen_asr_long_audio_auto_filetrans") }
    }

    weak var aiService: AIService?

    private var waitingQueue: [RecordingItem] = []
    private var engineOverrides: [UUID: ASREngineType] = [:]
    private var isRunningTask = false
    private var activeTranscriptionTask: Task<Void, Never>?
    private var currentBgTaskID: UIBackgroundTaskIdentifier = .invalid
    private var scopedBgTasks: [UUID: UIBackgroundTaskIdentifier] = [:]

    var isBusy: Bool { activeTitle != nil || pendingItem != nil }
    var hasBottomHUD: Bool { isBusy || latestFailureBanner != nil }

    init() {
        let savedEngine = UserDefaults.standard.string(forKey: "asr_engine_type") ?? ASREngineType.tinyASR.rawValue
        self.engineType = ASREngineType.fromStored(savedEngine)
        if UserDefaults.standard.object(forKey: "asr_high_accuracy_beam") == nil {
            self.highAccuracyBeam = true
        } else {
            self.highAccuracyBeam = UserDefaults.standard.bool(forKey: "asr_high_accuracy_beam")
        }
        self.autoAICorrect = UserDefaults.standard.bool(forKey: "asr_auto_ai_correct")
        self.qwenBaseURL = UserDefaults.standard.string(forKey: "qwen_asr_base_url") ?? QwenASREngine.defaultBaseURL
        self.qwenFlashModel = UserDefaults.standard.string(forKey: "qwen_asr_flash_model") ?? QwenASREngine.defaultFlashModel
        self.qwenFiletransModel = UserDefaults.standard.string(forKey: "qwen_asr_filetrans_model") ?? QwenASREngine.defaultFiletransModel
        if UserDefaults.standard.object(forKey: "qwen_asr_enable_itn") == nil {
            self.qwenEnableITN = true
        } else {
            self.qwenEnableITN = UserDefaults.standard.bool(forKey: "qwen_asr_enable_itn")
        }
        if UserDefaults.standard.object(forKey: "qwen_asr_diarization") == nil {
            self.qwenEnableDiarization = true
        } else {
            self.qwenEnableDiarization = UserDefaults.standard.bool(forKey: "qwen_asr_diarization")
        }
        if UserDefaults.standard.object(forKey: "qwen_asr_fast_concurrent") == nil {
            self.qwenFastConcurrentMode = true
        } else {
            self.qwenFastConcurrentMode = UserDefaults.standard.bool(forKey: "qwen_asr_fast_concurrent")
        }
        let savedConc = UserDefaults.standard.integer(forKey: "qwen_asr_concurrency_per_key")
        self.qwenConcurrencyPerKey = savedConc > 0 ? savedConc : 10
        if UserDefaults.standard.object(forKey: "qwen_asr_429_auto_fallback") == nil {
            self.qwen429AutoFallback = true
        } else {
            self.qwen429AutoFallback = UserDefaults.standard.bool(forKey: "qwen_asr_429_auto_fallback")
        }
        if UserDefaults.standard.object(forKey: "qwen_asr_long_audio_auto_filetrans") == nil {
            self.qwenLongAudioAutoFiletrans = true
        } else {
            self.qwenLongAudioAutoFiletrans = UserDefaults.standard.bool(forKey: "qwen_asr_long_audio_auto_filetrans")
        }
    }

    /// TinyASR 引擎（且非断点恢复任务）才需要校验本地模型。
    private func missingModels(for item: RecordingItem, modelManager: ModelDownloadManager) -> [OfflineModelID] {
        let effectiveEngine = engineOverrides[item.id] ?? engineType
        guard item.activeQwenTaskID.isEmpty, effectiveEngine == .tinyASR else { return [] }
        var missing: [OfflineModelID] = []
        if item.languageCode == "auto" {
            let downloadedCount = OfflineModelID.languagePacks.filter { modelManager.isDownloaded($0) }.count
            if downloadedCount == 0 {
                missing.append(.zh)
                if !modelManager.isDownloaded(.lid) { missing.append(.lid) }
            } else if downloadedCount > 1 && !modelManager.isDownloaded(.lid) {
                missing.append(.lid)
            }
        } else if let pack = OfflineModelID.pack(forLanguageCode: item.languageCode) {
            if !modelManager.isDownloaded(pack) { missing.append(pack) }
        }
        if !modelManager.isDownloaded(.vad) { missing.append(.vad) }
        return missing
    }

    func enqueue(item: RecordingItem, modelManager: ModelDownloadManager, overrideEngine: ASREngineType? = nil) {
        if let overrideEngine {
            engineOverrides[item.id] = overrideEngine
        }
        if latestFailureBanner?.recordingID == item.id {
            latestFailureBanner = nil
        }
        item.transcriptionStatus = .pending
        item.transcriptionError = ""
        if pendingItem?.id == item.id || waitingQueue.contains(where: { $0.id == item.id }) {
            return
        }
        waitingQueue.append(item)
        queuedCount = waitingQueue.count
        processNextIfNeeded(modelManager: modelManager)
    }

    func dismissFailureBanner() {
        latestFailureBanner = nil
    }

    /// 录音过程中已由 TinyASR 实时转写完成时调用：跳过重头离线识别，只做可选的 AI 同音纠错、智能命名与 .caf -> .m4a 无感压缩。
    func finalizeLiveTranscript(item: RecordingItem) {
        item.transcriptionStatus = .completed
        item.transcriptionError = ""
        let shouldAICorrect = autoAICorrect && aiService != nil && !item.segments.isEmpty
        let shouldSuggestTitle = !item.isManualTitle && !item.segments.isEmpty
        let needsCompression = item.audioFileURL?.pathExtension.lowercased() == "caf"
        guard shouldAICorrect || shouldSuggestTitle || needsCompression else {
            NotificationCenter.default.post(name: .wenShengLiveFinalizeCompleted, object: nil)
            return
        }

        let ai = aiService
        let audioURL = item.audioFileURL
        let bgToken = beginScopedBackgroundTask(name: "WenShengFinalizeLive")
        Task {
            defer {
                endScopedBackgroundTask(bgToken)
                NotificationCenter.default.post(name: .wenShengLiveFinalizeCompleted, object: nil)
            }
            if shouldAICorrect, let ai {
                _ = try? await ai.correctTranscriptSegments(item.segments)
                item.refreshPreviewSnippet()
                try? item.modelContext?.save()
            }
            if shouldSuggestTitle {
                await applySmartTitleIfNeeded(for: item, ai: ai)
            }
            if needsCompression, let url = audioURL,
               let m4aURL = await AudioRecorderService.compressCAFToM4A(at: url) {
                item.audioFileName = m4aURL.lastPathComponent
                try? item.modelContext?.save()
            }
        }
    }

    private func applySmartTitleIfNeeded(for item: RecordingItem, ai: AIService?) async {
        guard !item.isManualTitle, !item.segments.isEmpty else { return }
        let snippet = item.segments
            .sorted { $0.startTime < $1.startTime }
            .prefix(60)
            .map { "[\(formatTime($0.startTime))] \($0.text)" }
            .joined(separator: "\n")
        if let ai, ai.hasAPIKeyForSelectedProfile, !snippet.isEmpty,
           let suggested = try? await ai.suggestTitle(for: snippet) {
            let clean = suggested.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && !item.isManualTitle {
                item.title = clean
                try? item.modelContext?.save()
                return
            }
        }
        if !item.isManualTitle {
            item.title = RecordingItem.fallbackReadableTitle(
                for: item.createdAt,
                category: item.category,
                segments: item.segments
            )
            try? item.modelContext?.save()
        }
    }

    private func beginScopedBackgroundTask(name: String) -> UUID {
        let token = UUID()
        let manager = self
        let taskID = UIApplication.shared.beginBackgroundTask(withName: name) {
            Task { @MainActor in
                manager.endScopedBackgroundTask(token)
            }
        }
        if taskID != .invalid {
            scopedBgTasks[token] = taskID
        }
        return token
    }

    private func endScopedBackgroundTask(_ token: UUID) {
        guard let taskID = scopedBgTasks.removeValue(forKey: token),
              taskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(taskID)
    }

    func importAudioURL(
        _ url: URL,
        recorder: AudioRecorderService,
        modelManager: ModelDownloadManager,
        modelContext: ModelContext
    ) async throws {
        let imported = try await recorder.importAudio(from: url)
        let title = url.deletingPathExtension().lastPathComponent
        let item = RecordingItem(
            title: title.isEmpty ? "导入音频" : title,
            duration: imported.duration,
            audioFileName: imported.fileName,
            languageCode: "auto"
        )
        item.waveformSamples = imported.waveform
        modelContext.insert(item)
        try? modelContext.save()
        enqueue(item: item, modelManager: modelManager)
    }

    func downloadMissingAndResume(modelManager: ModelDownloadManager) {
        guard let item = pendingItem else { return }
        Task {
            for model in missingModels(for: item, modelManager: modelManager) {
                await modelManager.download(model)
            }
            self.missingModel = nil
            if let first = missingModels(for: item, modelManager: modelManager).first {
                self.missingModel = first
                return
            }
            self.startTranscription(item: item, modelManager: modelManager)
        }
    }

    func skipCurrentMissing(modelManager: ModelDownloadManager) {
        pendingItem = nil
        missingModel = nil
        activeTitle = nil
        activeStageLabel = ""
        progress = 0
        processNextIfNeeded(modelManager: modelManager)
    }

    func cancelCurrentTranscription(modelManager: ModelDownloadManager) {
        activeTranscriptionTask?.cancel()
        activeTranscriptionTask = nil
        if let current = pendingItem {
            current.transcriptionStatus = .failed
            current.transcriptionError = "已手动取消转写"
            try? current.modelContext?.save()
            AppLogger.log(.warning, category: .transcription, "用户手动取消转写《\(current.title)》")
        }
        isRunningTask = false
        pendingItem = nil
        missingModel = nil
        activeTitle = nil
        activeStageLabel = ""
        progress = 0
        endBackgroundKeepAlive()
        processNextIfNeeded(modelManager: modelManager)
    }

    private func processNextIfNeeded(modelManager: ModelDownloadManager) {
        guard !isRunningTask, missingModel == nil, pendingItem == nil else { return }
        guard !waitingQueue.isEmpty else {
            activeTitle = nil
            queuedCount = 0
            return
        }
        let next = waitingQueue.removeFirst()
        queuedCount = waitingQueue.count

        let missing = missingModels(for: next, modelManager: modelManager)
        if let first = missing.first {
            self.activeTitle = next.title
            self.missingModel = first
            self.pendingItem = next
            self.progress = 0
            return
        }
        startTranscription(item: next, modelManager: modelManager)
    }

    private func startTranscription(item: RecordingItem, modelManager: ModelDownloadManager) {
        isRunningTask = true
        pendingItem = item
        activeTitle = item.title
        activeStageLabel = "准备音频"
        progress = 0.08
        item.transcriptionStatus = .transcribing
        item.transcriptionError = ""
        let targetEngine = engineOverrides.removeValue(forKey: item.id) ?? engineType

        beginBackgroundKeepAlive()

        activeTranscriptionTask = Task {
            defer {
                endBackgroundKeepAlive()
            }

            guard let url = item.audioFileURL else {
                let errMsg = "找不到本地音频文件"
                item.transcriptionStatus = .failed
                item.transcriptionError = errMsg
                latestFailureBanner = TranscriptionFailureBanner(
                    recordingID: item.id,
                    title: item.title,
                    message: errMsg
                )
                try? item.modelContext?.save()
                finishCurrentItem(item, modelManager: modelManager)
                return
            }
            self.progress = 0.16

            let startWallTime = Date()
            var usedEngineName = targetEngine.shortTitle
            var asrSeconds: Double = 0
            var aiCorrectSeconds: Double = 0
            var compressSeconds: Double = 0
            var aiTitleSeconds: Double = 0
            var flashMetrics: QwenASREngine.FlashRunMetrics?

            AppLogger.log(.info, category: .transcription, "开始转写《\(item.title)》", detail: "引擎：\(targetEngine.rawValue) · 音频：\(formatTime(item.duration))")

            do {
                try Task.checkCancellation()
                let asrStart = Date()
                let result: (segments: [TranscriptSegment], detectedLanguage: String?)
                if !item.activeQwenTaskID.isEmpty {
                    // 断点续轮询上次未完成的千问长音频任务
                    let resumeBase = item.activeQwenBaseURL.isEmpty ? qwenBaseURL : item.activeQwenBaseURL
                    usedEngineName = "千问长音频"
                    activeStageLabel = "云端轮询"
                    result = try await QwenASREngine.shared.resumeFiletransTask(
                        taskID: item.activeQwenTaskID,
                        baseURL: resumeBase,
                        apiKey: QwenASREngine.readAPIKey()
                    )
                    item.activeQwenTaskID = ""
                    item.activeQwenBaseURL = ""
                    item.activeQwenModel = ""
                } else {
                    switch targetEngine {
                    case .tinyASR:
                        usedEngineName = "TinyASR 离线"
                        activeStageLabel = "离线识别"
                        result = try await TinyASRBridge.shared.transcribe(
                            audioURL: url,
                            languageCode: item.languageCode,
                            modelDirectory: modelManager.modelsDirectory,
                            highAccuracyBeam: highAccuracyBeam
                        )
                    case .appleSpeech:
                        usedEngineName = "苹果系统"
                        activeStageLabel = "系统识别"
                        result = try await AppleSpeechEngine.shared.transcribe(
                            audioURL: url,
                            languageCode: item.languageCode
                        )
                    case .qwenASR:
                        // 智能分流：≤ 20 分钟走 Flash 高并发切片（快速出稿）；> 20 分钟（开启超长智能分流或关闭极速并发时）走 Filetrans 长音频
                        let preferFiletrans = (!qwenFastConcurrentMode && item.duration > 180)
                            || (qwenLongAudioAutoFiletrans && item.duration > 20 * 60)
                        if preferFiletrans {
                            usedEngineName = qwenFastConcurrentMode ? "千问长音频(智能)" : "千问长音频"
                            activeStageLabel = "云端上传与识别"
                            let baseAtSubmit = qwenBaseURL
                            let modelAtSubmit = qwenFiletransModel
                            let qwenRes = try await QwenASREngine.shared.transcribe(
                                audioURL: url,
                                languageCode: item.languageCode,
                                useFiletrans: true,
                                baseURL: baseAtSubmit,
                                apiKey: QwenASREngine.readAPIKey(),
                                model: modelAtSubmit,
                                enableITN: qwenEnableITN,
                                enableDiarization: qwenEnableDiarization,
                                onTaskIDCreated: { taskID in
                                    item.activeQwenTaskID = taskID
                                    item.activeQwenBaseURL = baseAtSubmit
                                    item.activeQwenModel = modelAtSubmit
                                    try? item.modelContext?.save()
                                }
                            )
                            result = (qwenRes.segments, qwenRes.detectedLanguage)
                            item.activeQwenTaskID = ""
                            item.activeQwenBaseURL = ""
                            item.activeQwenModel = ""
                        } else {
                            usedEngineName = "千问极速并发"
                            activeStageLabel = "并发切片识别"
                            do {
                                let qwenRes = try await QwenASREngine.shared.transcribe(
                                    audioURL: url,
                                    languageCode: item.languageCode,
                                    useFiletrans: false,
                                    baseURL: qwenBaseURL,
                                    apiKey: QwenASREngine.readAPIKey(),
                                    model: qwenFlashModel,
                                    fallbackFiletransModel: qwenFiletransModel,
                                    allow429FallbackToFiletrans: qwen429AutoFallback,
                                    enableITN: qwenEnableITN,
                                    enableDiarization: qwenEnableDiarization,
                                    concurrencyPerKey: qwenConcurrencyPerKey,
                                    expectedDuration: item.duration,
                                    onProgress: { [weak self] frac in
                                        self?.progress = 0.18 + frac * 0.65
                                    }
                                )
                                result = (qwenRes.segments, qwenRes.detectedLanguage)
                                flashMetrics = qwenRes.metrics
                                if let fb = qwenRes.fallbackLabel {
                                    usedEngineName = fb
                                }
                            } catch {
                                let nsErr = error as NSError
                                // 429 三级终极兜底：千问 Flash 与 Filetrans 均被限流时，自动切至本机端侧引擎（苹果系统 / TinyASR）
                                guard qwen429AutoFallback, nsErr.domain == "QwenASR", nsErr.code == 429 else {
                                    throw error
                                }
                                activeStageLabel = "本地兜底识别"
                                AppLogger.log(.warning, category: .transcription, "云端全池 429 限流，触发本地端侧兜底")
                                let localRes = try await fallbackLocalASR(
                                    item: item,
                                    audioURL: url,
                                    modelManager: modelManager
                                )
                                result = (localRes.segments, localRes.detectedLanguage)
                                usedEngineName = localRes.engineName
                            }
                        }
                    }
                }
                asrSeconds = Date().timeIntervalSince(asrStart)

                try Task.checkCancellation()
                self.progress = 0.83
                item.segments = result.segments
                item.transcriptionStatus = .completed
                item.transcriptionError = ""
                if let detected = result.detectedLanguage {
                    item.languageCode = detected
                }

                if autoAICorrect, let ai = aiService {
                    activeStageLabel = "AI 并发纠错"
                    self.progress = 0.84
                    let correctStart = Date()
                    _ = try? await ai.correctTranscriptSegments(item.segments) { [weak self] frac in
                        self?.progress = 0.84 + frac * 0.11
                    }
                    aiCorrectSeconds = Date().timeIntervalSince(correctStart)
                }
                item.refreshPreviewSnippet()

                if url.pathExtension.lowercased() == "caf" {
                    activeStageLabel = "压缩音频"
                    let compStart = Date()
                    if let m4aURL = await AudioRecorderService.compressCAFToM4A(at: url) {
                        item.audioFileName = m4aURL.lastPathComponent
                    }
                    compressSeconds = Date().timeIntervalSince(compStart)
                }

                activeStageLabel = "智能起名"
                let titleStart = Date()
                await applySmartTitleIfNeeded(for: item, ai: aiService)
                aiTitleSeconds = Date().timeIntervalSince(titleStart)

                let totalSeconds = max(Date().timeIntervalSince(startWallTime), 0.1)
                // 记录纯粹的语音识别耗时，方便横向对比引擎真实速度；全阶段明细见日志分析中心
                item.transcriptionDurationSeconds = max(asrSeconds, 0.1)
                item.transcriptionEngineName = usedEngineName
                self.progress = 0.99

                let rec = TranscriptionTelemetryRecord(
                    id: UUID(),
                    timestamp: Date(),
                    recordingTitle: item.title,
                    audioDuration: item.duration,
                    engineName: usedEngineName,
                    totalSeconds: totalSeconds,
                    asrSeconds: asrSeconds,
                    aiCorrectSeconds: aiCorrectSeconds,
                    compressSeconds: compressSeconds,
                    aiTitleSeconds: aiTitleSeconds,
                    sliceCount: flashMetrics?.sliceCount ?? 0,
                    rateLimit429Count: flashMetrics?.rateLimit429Count ?? 0,
                    retryCount: flashMetrics?.retryCount ?? 0,
                    endpointSummary: flashMetrics?.endpointSummary ?? "",
                    succeeded: true,
                    errorMessage: ""
                )
                AppLogger.recordTranscription(rec)
                AppLogger.log(
                    .info,
                    category: .transcription,
                    "转写完成《\(item.title)》：ASR \(formatTime(asrSeconds)) / 总耗时 \(formatTime(totalSeconds))",
                    detail: "AI纠错 \(formatTime(aiCorrectSeconds)) · 压缩 \(formatTime(compressSeconds)) · 段数 \(item.segments.count)"
                )
            } catch is CancellationError {
                item.transcriptionStatus = .failed
                item.transcriptionError = "已取消转写"
                try? item.modelContext?.save()
                return
            } catch {
                // 非网络超时类的任务级终态失败才清除断点 taskID
                let nsErr = error as NSError
                if nsErr.domain == "QwenASR", (nsErr.code == -4 || nsErr.code == -5 || nsErr.code == 404) {
                    item.activeQwenTaskID = ""
                    item.activeQwenBaseURL = ""
                    item.activeQwenModel = ""
                }
                item.transcriptionStatus = .failed
                item.transcriptionError = error.localizedDescription
                latestFailureBanner = TranscriptionFailureBanner(
                    recordingID: item.id,
                    title: item.title,
                    message: error.localizedDescription
                )
                let totalSeconds = max(Date().timeIntervalSince(startWallTime), 0.1)
                let rec = TranscriptionTelemetryRecord(
                    id: UUID(),
                    timestamp: Date(),
                    recordingTitle: item.title,
                    audioDuration: item.duration,
                    engineName: usedEngineName,
                    totalSeconds: totalSeconds,
                    asrSeconds: asrSeconds > 0 ? asrSeconds : totalSeconds,
                    aiCorrectSeconds: aiCorrectSeconds,
                    compressSeconds: compressSeconds,
                    aiTitleSeconds: aiTitleSeconds,
                    sliceCount: flashMetrics?.sliceCount ?? 0,
                    rateLimit429Count: flashMetrics?.rateLimit429Count ?? 0,
                    retryCount: flashMetrics?.retryCount ?? 0,
                    endpointSummary: flashMetrics?.endpointSummary ?? "",
                    succeeded: false,
                    errorMessage: error.localizedDescription
                )
                AppLogger.recordTranscription(rec)
                AppLogger.log(.error, category: .transcription, "转写失败《\(item.title)》", detail: error.localizedDescription)
            }
            try? item.modelContext?.save()
            finishCurrentItem(item, modelManager: modelManager)
        }
    }

    private func fallbackLocalASR(
        item: RecordingItem,
        audioURL: URL,
        modelManager: ModelDownloadManager
    ) async throws -> (segments: [TranscriptSegment], detectedLanguage: String?, engineName: String) {
        // 优先使用苹果系统引擎（无需额外下载包），失败后再尝试本机已缓存的 TinyASR 离线模型
        do {
            let appleRes = try await AppleSpeechEngine.shared.transcribe(
                audioURL: audioURL,
                languageCode: item.languageCode
            )
            return (appleRes.segments, appleRes.detectedLanguage, "苹果系统(429兜底)")
        } catch {
            let canUseTinyASR = hasLocalTinyASRModels(for: item.languageCode, modelManager: modelManager)
            if canUseTinyASR {
                let tinyRes = try await TinyASRBridge.shared.transcribe(
                    audioURL: audioURL,
                    languageCode: item.languageCode,
                    modelDirectory: modelManager.modelsDirectory,
                    highAccuracyBeam: highAccuracyBeam
                )
                return (tinyRes.segments, tinyRes.detectedLanguage, "TinyASR(429兜底)")
            }
            throw error
        }
    }

    private func hasLocalTinyASRModels(for languageCode: String, modelManager: ModelDownloadManager) -> Bool {
        guard modelManager.isDownloaded(.vad) else { return false }
        if languageCode == "auto" {
            return OfflineModelID.languagePacks.contains { modelManager.isDownloaded($0) }
        }
        if let pack = OfflineModelID.pack(forLanguageCode: languageCode) {
            return modelManager.isDownloaded(pack)
        }
        return OfflineModelID.languagePacks.contains { modelManager.isDownloaded($0) }
    }

    private func beginBackgroundKeepAlive() {
        endBackgroundKeepAlive()
        currentBgTaskID = UIApplication.shared.beginBackgroundTask(withName: "WenShengTranscription") { [weak self] in
            let manager = self
            Task { @MainActor in
                manager?.endBackgroundKeepAlive()
            }
        }
    }

    private func endBackgroundKeepAlive() {
        if currentBgTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(currentBgTaskID)
            currentBgTaskID = .invalid
        }
    }

    private func finishCurrentItem(_ item: RecordingItem, modelManager: ModelDownloadManager) {
        self.activeTranscriptionTask = nil
        self.progress = 1.0
        self.activeStageLabel = ""
        self.isRunningTask = false
        self.pendingItem = nil
        self.activeTitle = nil
        self.processNextIfNeeded(modelManager: modelManager)
    }
}
