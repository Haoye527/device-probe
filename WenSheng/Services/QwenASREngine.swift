import Foundation
import AVFoundation

/// 阿里云百炼（DashScope）千问语音识别引擎：
/// - `qwen-audio-3.1-asr-flash`：智能静音边界切片 + 多 API 池滑动窗口高并发同步转写（目标 ~1 分钟出稿）
/// - `qwen-audio-3.1-asr-flash-filetrans`：长音频异步转写接口（临时 OSS 上传 + 异步任务轮询 + 说话人分离）
final class QwenASREngine: @unchecked Sendable {
    static let shared = QwenASREngine()

    private let highConcurrencySession: URLSession

    private init() {
        let config = URLSessionConfiguration.default
        // 突破 iOS 默认每 Host 仅 6 条并发连接的隐形瓶颈，支持多 Key 高并发切片同时上传识别
        config.httpMaximumConnectionsPerHost = 32
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 300
        config.waitsForConnectivity = true
        self.highConcurrencySession = URLSession(configuration: config)
    }

    static let defaultBaseURL = "https://dashscope.aliyuncs.com/api/v1"
    static let defaultFlashModel = "qwen-audio-3.1-asr-flash"
    static let defaultFiletransModel = "qwen-audio-3.1-asr-flash-filetrans"
    private static let apiKeyAccount = "qwen_dashscope_asr_apikey"
    private static let extraEndpointsKey = "qwen_asr_extra_endpoints_v1"

    static func readAPIKey() -> String {
        KeychainHelper.read(for: apiKeyAccount)
    }

    static func saveAPIKey(_ key: String) {
        KeychainHelper.save(key.trimmingCharacters(in: .whitespacesAndNewlines), for: apiKeyAccount)
    }

    static func loadExtraEndpoints() -> [QwenAPIEndpoint] {
        guard let data = UserDefaults.standard.data(forKey: extraEndpointsKey),
              let decoded = try? JSONDecoder().decode([QwenAPIEndpoint].self, from: data) else {
            return []
        }
        return decoded
    }

    static func saveExtraEndpoints(_ endpoints: [QwenAPIEndpoint]) {
        if let encoded = try? JSONEncoder().encode(endpoints) {
            UserDefaults.standard.set(encoded, forKey: extraEndpointsKey)
        }
    }

    static func readExtraAPIKey(for id: UUID) -> String {
        KeychainHelper.read(for: "qwen_extra_\(id.uuidString)")
    }

    static func saveExtraAPIKey(_ key: String, for id: UUID) {
        KeychainHelper.save(key.trimmingCharacters(in: .whitespacesAndNewlines), for: "qwen_extra_\(id.uuidString)")
    }

    struct ResolvedCredential: Sendable {
        let label: String
        let apiBase: URL
        let apiKey: String
    }

    static func resolvedCredentials(primaryBaseURL: String, primaryAPIKey: String) throws -> [ResolvedCredential] {
        var list: [ResolvedCredential] = []
        var dedup = Set<String>()

        func appendIfValid(label: String, rawBase: String, rawKey: String) {
            let trimmedKey = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKey.isEmpty,
                  let base = try? normalizedAPIV1Base(rawBase) else { return }
            let dedupKey = "\(base.absoluteString)|\(trimmedKey)"
            guard !dedup.contains(dedupKey) else { return }
            dedup.insert(dedupKey)
            list.append(ResolvedCredential(label: label, apiBase: base, apiKey: trimmedKey))
        }

        appendIfValid(label: "主节点", rawBase: primaryBaseURL, rawKey: primaryAPIKey)
        for ep in loadExtraEndpoints() where ep.isEnabled {
            appendIfValid(label: ep.name, rawBase: ep.baseURL, rawKey: readExtraAPIKey(for: ep.id))
        }
        guard !list.isEmpty else {
            throw NSError(domain: "QwenASR", code: 401,
                          userInfo: [NSLocalizedDescriptionKey: "请先在设置中配置至少一个千问 ASR（DashScope）API Key"])
        }
        return list
    }

    /// 归一化 DashScope API v1 根地址，支持北京/新加坡/专属 Workspace 域名及带尾斜杠地址。
    static func normalizedAPIV1Base(_ raw: String) throws -> URL {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { s = defaultBaseURL }
        while s.hasSuffix("/") { s.removeLast() }
        if !s.lowercased().hasPrefix("http://"), !s.lowercased().hasPrefix("https://") {
            s = "https://" + s
        }
        // 去掉用户可能多粘贴的具体端点后缀
        for suffix in [
            "/services/aigc/multimodal-generation/generation",
            "/services/audio/asr/transcription",
            "/uploads"
        ] {
            if s.lowercased().hasSuffix(suffix) {
                s = String(s.dropLast(suffix.count))
                break
            }
        }
        if !s.lowercased().hasSuffix("/api/v1") {
            s += "/api/v1"
        }
        guard let url = URL(string: s), url.host != nil else {
            throw NSError(domain: "QwenASR", code: 400,
                          userInfo: [NSLocalizedDescriptionKey: "DashScope Base URL 格式无效：\(raw)"])
        }
        return url
    }

    struct FlashRunMetrics: Sendable {
        let sliceCount: Int
        let rateLimit429Count: Int
        let retryCount: Int
        let endpointSummary: String
    }

    func transcribe(
        audioURL: URL,
        languageCode: String,
        useFiletrans: Bool,
        baseURL: String,
        apiKey: String,
        model: String,
        fallbackFiletransModel: String? = nil,
        allow429FallbackToFiletrans: Bool = true,
        enableITN: Bool = true,
        enableDiarization: Bool = true,
        concurrencyPerKey: Int = 10,
        expectedDuration: TimeInterval = 0,
        onProgress: (@MainActor (Double) -> Void)? = nil,
        onTaskIDCreated: (@MainActor (String) -> Void)? = nil
    ) async throws -> (segments: [TranscriptSegment], detectedLanguage: String?, fallbackLabel: String?, metrics: FlashRunMetrics?) {
        let credentials = try Self.resolvedCredentials(primaryBaseURL: baseURL, primaryAPIKey: apiKey)
        let primary = credentials[0]
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModel = trimmedModel.isEmpty ? (useFiletrans ? Self.defaultFiletransModel : Self.defaultFlashModel) : trimmedModel

        if useFiletrans {
            let res = try await transcribeFiletrans(
                audioURL: audioURL,
                languageCode: languageCode,
                apiBase: primary.apiBase,
                apiKey: primary.apiKey,
                model: effectiveModel,
                enableITN: enableITN,
                enableDiarization: enableDiarization,
                onTaskIDCreated: onTaskIDCreated
            )
            return (res.segments, res.detectedLanguage, nil, nil)
        } else {
            do {
                let res = try await transcribeFlashConcurrent(
                    audioURL: audioURL,
                    languageCode: languageCode,
                    credentials: credentials,
                    model: effectiveModel,
                    enableITN: enableITN,
                    concurrencyPerKey: max(4, min(concurrencyPerKey, 18)),
                    expectedDuration: expectedDuration,
                    onProgress: onProgress
                )
                return (res.segments, res.detectedLanguage, nil, res.metrics)
            } catch {
                let nsErr = error as NSError
                guard allow429FallbackToFiletrans, nsErr.code == 429 else {
                    throw error
                }
                AppLogger.log(.warning, category: .network, "Flash 高并发全池触发 429，自动降级千问 Filetrans 异步通道")
                // 429 二级兜底：Flash 并发切片全池均触及限流时，自动切换 Filetrans 单任务异步通道（只提交 1 次请求）
                let ftModelClean = (fallbackFiletransModel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let ftModel = ftModelClean.isEmpty ? Self.defaultFiletransModel : ftModelClean
                var lastFTError: Error = error
                for cred in credentials {
                    try Task.checkCancellation()
                    do {
                        let res = try await transcribeFiletrans(
                            audioURL: audioURL,
                            languageCode: languageCode,
                            apiBase: cred.apiBase,
                            apiKey: cred.apiKey,
                            model: ftModel,
                            enableITN: enableITN,
                            enableDiarization: enableDiarization,
                            onTaskIDCreated: onTaskIDCreated
                        )
                        return (res.segments, res.detectedLanguage, "千问异步(429兜底)", nil)
                    } catch {
                        lastFTError = error
                        if (error as NSError).code != 429 {
                            throw error
                        }
                    }
                }
                throw lastFTError
            }
        }
    }

    /// 断点续轮询：App 重启或后台恢复后直接接管已有 task_id 拉取结果，不重复上传和计费。
    func resumeFiletransTask(
        taskID: String,
        baseURL: String,
        apiKey: String
    ) async throws -> (segments: [TranscriptSegment], detectedLanguage: String?) {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw NSError(domain: "QwenASR", code: 401,
                          userInfo: [NSLocalizedDescriptionKey: "请先在设置中配置千问 ASR（DashScope）API Key"])
        }
        let apiBase = try Self.normalizedAPIV1Base(baseURL)
        let transcriptionURL = try await pollTaskUntilSucceeded(
            apiBase: apiBase,
            apiKey: trimmedKey,
            taskID: taskID
        )
        return try await fetchAndParseTranscriptionResult(from: transcriptionURL)
    }

    /// 用 0.25 秒静音 WAV 测试千问 ASR API Key 与端点连通性（校验鉴权与模型可用性）。
    func testConnectivity(baseURL: String, apiKey: String, model: String) async throws {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw NSError(domain: "QwenASR", code: 401,
                          userInfo: [NSLocalizedDescriptionKey: "请先填写 DashScope API Key"])
        }
        let apiBase = try Self.normalizedAPIV1Base(baseURL)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetModel = trimmedModel.isEmpty ? Self.defaultFlashModel : trimmedModel

        if targetModel.lowercased().contains("filetrans") {
            // filetrans 模型通过 getPolicy 凭证接口直接校验鉴权与模型名，不创建异步计费任务
            _ = try await fetchUploadPolicy(apiBase: apiBase, apiKey: trimmedKey, model: targetModel)
            return
        }

        let silentSamples = [Float](repeating: 0, count: 4000) // 0.25s @ 16kHz
        _ = try await callMultimodalASR(
            wavData: Self.encodeWAV16kMono(samples: silentSamples),
            languageCode: "zh",
            apiBase: apiBase,
            apiKey: trimmedKey,
            model: targetModel,
            enableITN: true
        )
    }

    // MARK: - 模式 1：智能静音切片 + 多 API 池滑动窗口高并发（目标 ~1 分钟出稿）

    private struct FlashChunkJob: Sendable {
        let index: Int
        let startTime: Double
        let endTime: Double
        let wavData: Data
    }

    private struct FlashChunkResult: Sendable {
        let index: Int
        let startTime: Double
        let endTime: Double
        let text: String
        let detectedLanguage: String?
    }

    /// 多 API 池调度器：按最低在途数均衡分配，遇 429/5xx 触发 AIMD 自适应降速 + 单节点冷却并无缝切换其他 Key 重试。
    private actor EndpointPool {
        struct SlotState {
            let credential: ResolvedCredential
            var inFlight: Int = 0
            var cooldownUntil: Date? = nil
            var failures: Int = 0
        }

        private var slots: [SlotState]
        private let maxWorkerCeiling: Int
        private var dynamicConcurrentLimit: Int
        private var totalInFlight: Int = 0
        private var consecutiveSuccesses: Int = 0

        init(credentials: [ResolvedCredential], initialLimit: Int) {
            self.slots = credentials.map { SlotState(credential: $0) }
            self.maxWorkerCeiling = max(2, initialLimit)
            self.dynamicConcurrentLimit = max(2, initialLimit)
        }

        var count: Int { slots.count }

        func acquire() async throws -> (index: Int, credential: ResolvedCredential) {
            while true {
                try Task.checkCancellation()
                let now = Date()
                if totalInFlight < dynamicConcurrentLimit {
                    let healthyIndices = slots.indices.filter { idx in
                        if let until = slots[idx].cooldownUntil, until > now {
                            return false
                        }
                        return true
                    }
                    if let chosen = healthyIndices.min(by: { slots[$0].inFlight < slots[$1].inFlight }) {
                        slots[chosen].inFlight += 1
                        totalInFlight += 1
                        return (chosen, slots[chosen].credential)
                    }
                }
                let earliest = slots.compactMap { $0.cooldownUntil }.min() ?? now.addingTimeInterval(0.35)
                let waitSeconds = min(max(earliest.timeIntervalSince(now), 0.12), 2.5)
                try await Task.sleep(nanoseconds: UInt64(waitSeconds * 1_000_000_000))
            }
        }

        func releaseSuccess(index: Int) {
            totalInFlight = max(0, totalInFlight - 1)
            guard slots.indices.contains(index) else { return }
            slots[index].inFlight = max(0, slots[index].inFlight - 1)
            slots[index].failures = 0
            slots[index].cooldownUntil = nil

            consecutiveSuccesses += 1
            if consecutiveSuccesses >= 8 && dynamicConcurrentLimit < maxWorkerCeiling {
                dynamicConcurrentLimit += 1
                consecutiveSuccesses = 0
            }
        }

        func releaseFailure(index: Int, statusCode: Int, retryAfter: TimeInterval? = nil) {
            totalInFlight = max(0, totalInFlight - 1)
            guard slots.indices.contains(index) else { return }
            slots[index].inFlight = max(0, slots[index].inFlight - 1)
            slots[index].failures += 1

            let delay: TimeInterval
            if statusCode == 401 || statusCode == 403 {
                delay = 120.0
            } else if statusCode == 429 {
                // AIMD 遇 429 立即减半并发上限，防止全部协程同时惊群撞限流
                consecutiveSuccesses = 0
                dynamicConcurrentLimit = max(2, dynamicConcurrentLimit / 2)
                let expDelay = min(1.5 * pow(2.0, Double(min(slots[index].failures - 1, 3))), 12.0)
                delay = min(max(retryAfter ?? 0, expDelay), 20.0)
            } else {
                delay = min(0.8 * Double(slots[index].failures), 4.0)
            }
            slots[index].cooldownUntil = Date().addingTimeInterval(delay)
        }
    }

    /// 流式静音边界切片器：每次批量解码 10 秒音频减少线程切换开销，并在 30s~45s 窗口内寻找最低能量停顿点切分。
    private actor SliceFeeder {
        private let reader: TinyASRBridge.PCMWindowReader
        private let oneSecondSamples = 16000
        private let batchReadSamples = 16000 * 10
        private let minSliceSeconds = 30
        private let maxSliceSeconds = 45
        private var nextChunkIndex = 0
        private var nextChunkStartSample = 0
        private var totalSamplesRead = 0
        private var pendingReadBuffer: [Float] = []
        private var overflowSamples: [Float] = []
        private var reachedEOF = false
        private var processedSeconds: Double = 0

        init(reader: TinyASRBridge.PCMWindowReader) {
            self.reader = reader
        }

        func stats() -> (totalDuration: Double, processedSeconds: Double) {
            (Double(totalSamplesRead) / 16000.0, processedSeconds)
        }

        func addProcessed(seconds: Double) {
            processedSeconds += seconds
        }

        private func nextOneSecondFrame() async -> [Float]? {
            if pendingReadBuffer.count < oneSecondSamples && !reachedEOF {
                let block = await Task.detached(priority: .userInitiated) {
                    self.reader.nextWindow(maxSamples: self.batchReadSamples)
                }.value
                if let block, !block.isEmpty {
                    pendingReadBuffer.append(contentsOf: block)
                    totalSamplesRead += block.count
                } else {
                    reachedEOF = true
                }
            }
            guard !pendingReadBuffer.isEmpty else { return nil }
            let take = min(oneSecondSamples, pendingReadBuffer.count)
            let slice = Array(pendingReadBuffer.prefix(take))
            pendingReadBuffer.removeFirst(take)
            return slice
        }

        func nextJob() async -> FlashChunkJob? {
            while !reachedEOF || !pendingReadBuffer.isEmpty || !overflowSamples.isEmpty {
                var buffer: [Float] = []
                buffer.reserveCapacity(maxSliceSeconds * oneSecondSamples)
                if !overflowSamples.isEmpty {
                    buffer.append(contentsOf: overflowSamples)
                    overflowSamples.removeAll(keepingCapacity: true)
                }

                let startSample = nextChunkStartSample
                var quietestSplitSamples: Int?
                var quietestRMS: Float = .greatestFiniteMagnitude
                var hitDeepSilence = false

                while buffer.count < maxSliceSeconds * oneSecondSamples {
                    guard let frame = await nextOneSecondFrame(), !frame.isEmpty else {
                        break
                    }

                    buffer.append(contentsOf: frame)

                    if buffer.count >= minSliceSeconds * oneSecondSamples {
                        let frameRMS = QwenASREngine.rms(frame)
                        if frameRMS < 0.0045 {
                            hitDeepSilence = true
                            break
                        }
                        if frameRMS < quietestRMS {
                            quietestRMS = frameRMS
                            quietestSplitSamples = buffer.count
                        }
                    }
                }

                guard !buffer.isEmpty else { return nil }

                let currentSlice: [Float]
                if !hitDeepSilence, (!reachedEOF || !pendingReadBuffer.isEmpty),
                   let splitAt = quietestSplitSamples,
                   splitAt >= minSliceSeconds * oneSecondSamples,
                   splitAt < buffer.count {
                    currentSlice = Array(buffer[..<splitAt])
                    overflowSamples = Array(buffer[splitAt...])
                } else {
                    currentSlice = buffer
                }

                nextChunkStartSample += currentSlice.count
                let startTime = Double(startSample) / 16000.0
                let endTime = Double(startSample + currentSlice.count) / 16000.0
                var enhanced = currentSlice
                TinyASRBridge.enhanceSpeechPCM(&enhanced, maxGain: 4.5)

                guard QwenASREngine.rms(enhanced) >= 0.0018 else {
                    processedSeconds += (endTime - startTime)
                    continue
                }

                let idx = nextChunkIndex
                nextChunkIndex += 1
                let wav = QwenASREngine.encodeWAV16kMono(samples: enhanced)
                return FlashChunkJob(index: idx, startTime: startTime, endTime: endTime, wavData: wav)
            }
            return nil
        }
    }

    private actor PoolMetrics {
        var rateLimit429Count = 0
        var retryCount = 0
        var endpointSuccesses: [String: Int] = [:]

        func recordSuccess(label: String) {
            endpointSuccesses[label, default: 0] += 1
        }

        func recordFailure(statusCode: Int, willRetry: Bool) {
            if statusCode == 429 {
                rateLimit429Count += 1
            }
            if willRetry {
                retryCount += 1
            }
        }

        func snapshot(sliceCount: Int) -> FlashRunMetrics {
            let summary = endpointSuccesses
                .sorted { $0.key < $1.key }
                .map { "\($0.key):\($0.value)" }
                .joined(separator: ", ")
            return FlashRunMetrics(
                sliceCount: sliceCount,
                rateLimit429Count: rateLimit429Count,
                retryCount: retryCount,
                endpointSummary: summary
            )
        }
    }

    private func transcribeFlashConcurrent(
        audioURL: URL,
        languageCode: String,
        credentials: [ResolvedCredential],
        model: String,
        enableITN: Bool,
        concurrencyPerKey: Int,
        expectedDuration: TimeInterval,
        onProgress: (@MainActor (Double) -> Void)?
    ) async throws -> (segments: [TranscriptSegment], detectedLanguage: String?, metrics: FlashRunMetrics) {
        guard let reader = TinyASRBridge.PCMWindowReader(url: audioURL) else {
            throw NSError(domain: "QwenASR", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "音频解码为空，无法转写"])
        }

        let workerCount = min(max(credentials.count * concurrencyPerKey, 6), 32)
        let pool = EndpointPool(credentials: credentials, initialLimit: workerCount)
        let feeder = SliceFeeder(reader: reader)
        let metrics = PoolMetrics()
        let engine = self

        let chunkResults: [FlashChunkResult] = try await withThrowingTaskGroup(of: [FlashChunkResult].self) { group in
            for _ in 0..<workerCount {
                group.addTask {
                    var localResults: [FlashChunkResult] = []
                    while let job = await feeder.nextJob() {
                        try Task.checkCancellation()
                        let res = try await engine.callMultimodalASRWithFailover(
                            wavData: job.wavData,
                            languageCode: languageCode,
                            pool: pool,
                            metrics: metrics,
                            model: model,
                            enableITN: enableITN
                        )
                        localResults.append(FlashChunkResult(
                            index: job.index,
                            startTime: job.startTime,
                            endTime: job.endTime,
                            text: res.text,
                            detectedLanguage: res.detectedLanguage
                        ))
                        await feeder.addProcessed(seconds: job.endTime - job.startTime)
                        if let onProgress {
                            let st = await feeder.stats()
                            let denom = max(expectedDuration, st.totalDuration, 1.0)
                            let frac = min(max(st.processedSeconds / denom, 0.02), 0.99)
                            await onProgress(frac)
                        }
                    }
                    return localResults
                }
            }

            var merged: [FlashChunkResult] = []
            for try await workerBatch in group {
                merged.append(contentsOf: workerBatch)
            }
            return merged
        }

        let finalStats = await feeder.stats()
        guard finalStats.totalDuration > 0 else {
            throw NSError(domain: "QwenASR", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "音频解码为空，无法转写"])
        }

        let runMetrics = await metrics.snapshot(sliceCount: chunkResults.count)
        if runMetrics.rateLimit429Count > 0 {
            AppLogger.log(
                .warning,
                category: .network,
                "千问并发转写触发 \(runMetrics.rateLimit429Count) 次 429 限流（重试 \(runMetrics.retryCount) 次）",
                detail: "切片 \(runMetrics.sliceCount) 个 · 节点：\(runMetrics.endpointSummary)"
            )
        }

        var segments: [TranscriptSegment] = []
        var detectedLang: String?
        for item in chunkResults.sorted(by: { $0.index < $1.index }) {
            if detectedLang == nil { detectedLang = item.detectedLanguage }
            if !item.text.isEmpty {
                segments.append(contentsOf: Self.splitTextIntoTimedSegments(item.text, start: item.startTime, end: item.endTime))
            }
        }

        if segments.isEmpty {
            return ([TranscriptSegment(startTime: 0, endTime: finalStats.totalDuration, text: "（未识别到语音）")], detectedLang, runMetrics)
        }
        return (segments, detectedLang, runMetrics)
    }

    private func callMultimodalASRWithFailover(
        wavData: Data,
        languageCode: String,
        pool: EndpointPool,
        metrics: PoolMetrics,
        model: String,
        enableITN: Bool
    ) async throws -> (text: String, detectedLanguage: String?) {
        let maxAttempts = max(6, await pool.count * 2 + 2)
        var lastError: Error?

        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            let slot = try await pool.acquire()
            do {
                let res = try await callMultimodalASR(
                    wavData: wavData,
                    languageCode: languageCode,
                    apiBase: slot.credential.apiBase,
                    apiKey: slot.credential.apiKey,
                    model: model,
                    enableITN: enableITN
                )
                await pool.releaseSuccess(index: slot.index)
                await metrics.recordSuccess(label: slot.credential.label)
                return res
            } catch {
                let nsErr = error as NSError
                let retryAfter = nsErr.userInfo["RetryAfterSeconds"] as? TimeInterval
                await pool.releaseFailure(index: slot.index, statusCode: nsErr.code, retryAfter: retryAfter)
                let willRetry = nsErr.code != 400 && attempt < maxAttempts - 1
                await metrics.recordFailure(statusCode: nsErr.code, willRetry: willRetry)
                lastError = error
                // 400 参数错误直接抛出，不盲目重试
                if nsErr.code == 400 {
                    throw error
                }
                if attempt < maxAttempts - 1 {
                    let baseWait = nsErr.code == 429 ? UInt64.random(in: 350...900) : UInt64.random(in: 120...380)
                    try? await Task.sleep(nanoseconds: baseWait * 1_000_000)
                }
            }
        }
        throw lastError ?? NSError(domain: "QwenASR", code: -1, userInfo: [NSLocalizedDescriptionKey: "千问高并发请求失败"])
    }

    private func callMultimodalASR(
        wavData: Data,
        languageCode: String,
        apiBase: URL,
        apiKey: String,
        model: String,
        enableITN: Bool
    ) async throws -> (text: String, detectedLanguage: String?) {
        let url = apiBase.appendingPathComponent("services/aigc/multimodal-generation/generation")
        var req = URLRequest(url: url, timeoutInterval: 120)
        req.httpMethod = "POST"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("disable", forHTTPHeaderField: "X-DashScope-SSE")

        let dataURI = "data:audio/wav;base64,\(wavData.base64EncodedString())"
        let isQwen3 = Self.isLegacyQwen3ASRModel(model)

        let payload: [String: Any]
        if isQwen3 {
            var asrOptions: [String: Any] = [
                "enable_itn": enableITN,
                "enable_lid": true
            ]
            if let qwenLang = Self.qwenLanguageParam(for: languageCode) {
                asrOptions["language"] = qwenLang
            }
            payload = [
                "model": model,
                "input": [
                    "messages": [
                        [
                            "role": "user",
                            "content": [
                                ["audio": dataURI]
                            ]
                        ]
                    ]
                ],
                "parameters": [
                    "asr_options": asrOptions
                ]
            ]
        } else {
            // qwen-audio-3.1-asr-flash / qwen-audio-3.0-asr-flash / qwen-audio-4-asr 标准 HTTP 协议：
            // content 使用 type="input_audio"，且 parameters 必须显式指定 format="wav"（缺之会报 UNSUPPORTED_FORMAT: format is empty）
            var params: [String: Any] = [
                "format": "wav",
                "sample_rate": "16000"
            ]
            if let qwenLang = Self.qwenLanguageParam(for: languageCode) {
                params["language_hints"] = [qwenLang]
            }
            payload = [
                "model": model,
                "input": [
                    "messages": [
                        [
                            "role": "user",
                            "content": [
                                [
                                    "type": "input_audio",
                                    "input_audio": [
                                        "data": dataURI
                                    ]
                                ]
                            ]
                        ]
                    ]
                ],
                "parameters": params
            ]
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await highConcurrencySession.data(for: req)
        let httpResp = response as? HTTPURLResponse
        let status = httpResp?.statusCode ?? 0
        let retryAfter = Self.parseRetryAfter(httpResp)
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]

        if (200..<300).contains(status), let json {
            let output = json["output"] as? [String: Any]
            var extracted = ""
            var detected: String?

            // 1. qwen-audio-3.1 / 3.0（在 output 内）与 qwen-audio-4（在顶层）的直接文本/句段结构
            if let directText = (output?["text"] as? String) ?? (json["text"] as? String), !directText.isEmpty {
                extracted = directText
            } else if let sentences = (output?["sentences"] as? [[String: Any]]) ?? (json["sentences"] as? [[String: Any]]),
                      !sentences.isEmpty {
                extracted = sentences.compactMap { $0["text"] as? String }.joined()
            } else if let sentence = (output?["sentence"] as? [String: Any]) ?? (json["sentence"] as? [String: Any]),
                      let st = sentence["text"] as? String {
                extracted = st
            } else if let choices = output?["choices"] as? [[String: Any]],
                      let message = choices.first?["message"] as? [String: Any] {
                // 2. qwen3-asr-flash 兼容结构
                if let str = message["content"] as? String {
                    extracted = str
                } else if let parts = message["content"] as? [[String: Any]] {
                    extracted = parts.compactMap { $0["text"] as? String }.joined()
                }
                if let annotations = message["annotations"] as? [[String: Any]] {
                    for ann in annotations {
                        if let lang = ann["language"] as? String, !lang.isEmpty {
                            detected = Self.normalizeBackLanguageCode(lang)
                            break
                        }
                    }
                }
            } else if output != nil || json["request_id"] != nil {
                // 连通性测试发送 0.25s 静音时，部分版本只返回空 sentence/usage，也视作鉴权与格式通过
                extracted = ""
            } else {
                throw Self.dashScopeError(status: status, data: data, json: json, retryAfter: retryAfter)
            }
            return (extracted.trimmingCharacters(in: .whitespacesAndNewlines), detected)
        }

        // qwen-audio-3.1-asr-flash 对静音/无人声切片（含 0.25s 连通性测试音频）在鉴权与参数均合法后会返回
        // HTTP 400 [CLIENT_ERROR]: ASR_RESPONSE_HAVE_NO_WORDS；视作无语音空片段而非致命错误。
        if status == 400 {
            let errCode = (json?["code"] as? String) ?? ""
            let errMsg = (json?["message"] as? String) ?? (String(data: data, encoding: .utf8) ?? "")
            if errCode.localizedCaseInsensitiveContains("ASR_RESPONSE_HAVE_NO_WORDS")
                || errMsg.localizedCaseInsensitiveContains("ASR_RESPONSE_HAVE_NO_WORDS") {
                return ("", nil)
            }
        }

        throw Self.dashScopeError(status: status, data: data, json: json, retryAfter: retryAfter)
    }

    // MARK: - 模式 2：qwen-audio-3.1-asr-flash-filetrans（临时 OSS 上传 + 异步任务轮询）

    private struct UploadPolicy {
        let uploadHost: String
        let ossAccessKeyID: String
        let policy: String
        let signature: String
        let uploadDir: String
        let objectACL: String?
        let forbidOverwrite: String?
    }

    private func transcribeFiletrans(
        audioURL: URL,
        languageCode: String,
        apiBase: URL,
        apiKey: String,
        model: String,
        enableITN: Bool,
        enableDiarization: Bool,
        onTaskIDCreated: (@MainActor (String) -> Void)?
    ) async throws -> (segments: [TranscriptSegment], detectedLanguage: String?) {
        // 若为未压缩大体积 .caf，先压缩为 .m4a 加快上传并减少失败率
        var uploadFileURL = audioURL
        var tempM4A: URL?
        if audioURL.pathExtension.lowercased() == "caf" {
            let copyURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("qwen-upload-\(UUID().uuidString).caf")
            try? FileManager.default.copyItem(at: audioURL, to: copyURL)
            if let compressed = await AudioRecorderService.compressCAFToM4A(at: copyURL) {
                uploadFileURL = compressed
                tempM4A = compressed
            } else {
                try? FileManager.default.removeItem(at: copyURL)
            }
        }
        defer {
            if let tempM4A { try? FileManager.default.removeItem(at: tempM4A) }
        }

        // 1. 获取临时上传凭证并上传到 DashScope 临时 OSS
        let policy = try await fetchUploadPolicy(apiBase: apiBase, apiKey: apiKey, model: model)
        let ossURI = try await uploadFileToOSS(fileURL: uploadFileURL, policy: policy)

        // 2. 提交异步转写任务
        let taskID = try await submitFiletransTask(
            apiBase: apiBase,
            apiKey: apiKey,
            model: model,
            ossURI: ossURI,
            languageCode: languageCode,
            enableITN: enableITN,
            enableDiarization: enableDiarization
        )
        if let onTaskIDCreated {
            await onTaskIDCreated(taskID)
        }

        // 3. 轮询任务直到成功并拉取 transcription_url
        let transcriptionURL = try await pollTaskUntilSucceeded(
            apiBase: apiBase,
            apiKey: apiKey,
            taskID: taskID
        )

        // 4. 下载并解析带毫秒级时间戳的句段结果
        return try await fetchAndParseTranscriptionResult(from: transcriptionURL)
    }

    private func fetchUploadPolicy(apiBase: URL, apiKey: String, model: String) async throws -> UploadPolicy {
        var comps = URLComponents(url: apiBase.appendingPathComponent("uploads"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [
            URLQueryItem(name: "action", value: "getPolicy"),
            URLQueryItem(name: "model", value: model)
        ]
        guard let url = comps?.url else {
            throw NSError(domain: "QwenASR", code: 400, userInfo: [NSLocalizedDescriptionKey: "构造 uploads 请求失败"])
        }
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = "GET"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let (data, response) = try await highConcurrencySession.data(for: req)
        let httpResp = response as? HTTPURLResponse
        let status = httpResp?.statusCode ?? 0
        let retryAfter = Self.parseRetryAfter(httpResp)
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]

        guard (200..<300).contains(status),
              let d = json?["data"] as? [String: Any],
              let host = d["upload_host"] as? String,
              let keyId = d["oss_access_key_id"] as? String,
              let policy = d["policy"] as? String,
              let sig = d["signature"] as? String,
              let dir = d["upload_dir"] as? String else {
            throw Self.dashScopeError(status: status, data: data, json: json)
        }
        return UploadPolicy(
            uploadHost: host,
            ossAccessKeyID: keyId,
            policy: policy,
            signature: sig,
            uploadDir: dir,
            objectACL: d["x_oss_object_acl"] as? String,
            forbidOverwrite: d["x_oss_forbid_overwrite"] as? String
        )
    }

    private func uploadFileToOSS(fileURL: URL, policy: UploadPolicy) async throws -> String {
        guard let uploadURL = URL(string: policy.uploadHost) else {
            throw NSError(domain: "QwenASR", code: 400, userInfo: [NSLocalizedDescriptionKey: "OSS 上传地址无效"])
        }
        let fileData = try Data(contentsOf: fileURL)
        let fileName = fileURL.lastPathComponent
        let cleanDir = policy.uploadDir.hasSuffix("/") ? String(policy.uploadDir.dropLast()) : policy.uploadDir
        let objectKey = "\(cleanDir)/\(fileName)"
        let boundary = "Boundary-\(UUID().uuidString)"

        var body = Data()
        func appendField(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }

        appendField("OSSAccessKeyId", policy.ossAccessKeyID)
        appendField("policy", policy.policy)
        appendField("Signature", policy.signature)
        appendField("key", objectKey)
        if let acl = policy.objectACL, !acl.isEmpty {
            appendField("x-oss-object-acl", acl)
        }
        if let forbid = policy.forbidOverwrite, !forbid.isEmpty {
            appendField("x-oss-forbid-overwrite", forbid)
        }
        appendField("success_action_status", "200")

        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n".utf8))
        body.append(Data("Content-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(fileData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var req = URLRequest(url: uploadURL, timeoutInterval: 300)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        let (respData, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let detail = String(data: respData.prefix(300), encoding: .utf8) ?? ""
            throw NSError(domain: "QwenASR", code: status,
                          userInfo: [NSLocalizedDescriptionKey: "音频上传 OSS 失败（HTTP \(status)）：\(detail)"])
        }
        return "oss://\(objectKey)"
    }

    private func submitFiletransTask(
        apiBase: URL,
        apiKey: String,
        model: String,
        ossURI: String,
        languageCode: String,
        enableITN: Bool,
        enableDiarization: Bool
    ) async throws -> String {
        let url = apiBase.appendingPathComponent("services/audio/asr/transcription")
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("enable", forHTTPHeaderField: "X-DashScope-Async")
        req.setValue("enable", forHTTPHeaderField: "X-DashScope-OssResourceResolve")

        let isQwen3 = Self.isLegacyQwen3ASRModel(model)
        let inputObj: [String: Any]
        var params: [String: Any]

        if isQwen3 {
            inputObj = ["file_url": ossURI]
            params = [
                "enable_itn": enableITN,
                "enable_words": true,
                "diarization_enabled": enableDiarization
            ]
            if let qwenLang = Self.qwenLanguageParam(for: languageCode) {
                params["language"] = qwenLang
            }
        } else {
            // qwen-audio-3.1-asr-flash-filetrans 官方要求 input.file_urls 为数组且 parameters 必填
            inputObj = ["file_urls": [ossURI]]
            params = [
                "channel_id": [0],
                "diarization_enabled": enableDiarization
            ]
            if let qwenLang = Self.qwenLanguageParam(for: languageCode) {
                params["language_hints"] = [qwenLang]
            }
        }

        let payload: [String: Any] = [
            "model": model,
            "input": inputObj,
            "parameters": params
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await highConcurrencySession.data(for: req)
        let httpResp = response as? HTTPURLResponse
        let status = httpResp?.statusCode ?? 0
        let retryAfter = Self.parseRetryAfter(httpResp)
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]

        if (200..<300).contains(status),
           let output = json?["output"] as? [String: Any],
           let taskID = output["task_id"] as? String, !taskID.isEmpty {
            return taskID
        }
        throw Self.dashScopeError(status: status, data: data, json: json)
    }

    private func pollTaskUntilSucceeded(apiBase: URL, apiKey: String, taskID: String) async throws -> URL {
        let url = apiBase.appendingPathComponent("tasks/\(taskID)")
        let maxPolls = 400 // 最长约 10 分钟

        for _ in 0..<maxPolls {
            try Task.checkCancellation()
            var req = URLRequest(url: url, timeoutInterval: 30)
            req.httpMethod = "GET"
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

            let (data, response) = try await highConcurrencySession.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]

            guard (200..<300).contains(status),
                  let output = json?["output"] as? [String: Any],
                  let taskStatus = output["task_status"] as? String else {
                throw Self.dashScopeError(status: status, data: data, json: json)
            }

            switch taskStatus.uppercased() {
            case "SUCCEEDED":
                if let result = output["result"] as? [String: Any],
                   let urlStr = result["transcription_url"] as? String,
                   let resURL = URL(string: urlStr) {
                    return resURL
                }
                if let results = output["results"] as? [[String: Any]] {
                    if let ok = results.first(where: { ($0["subtask_status"] as? String)?.uppercased() == "SUCCEEDED" }),
                       let urlStr = ok["transcription_url"] as? String,
                       let resURL = URL(string: urlStr) {
                        return resURL
                    }
                    if let urlStr = results.first?["transcription_url"] as? String,
                       let resURL = URL(string: urlStr) {
                        return resURL
                    }
                    if let failed = results.first(where: { ($0["subtask_status"] as? String)?.uppercased() == "FAILED" }) {
                        let subMsg = (failed["message"] as? String) ?? (failed["code"] as? String) ?? "SUBTASK_FAILED"
                        throw NSError(domain: "QwenASR", code: -5,
                                      userInfo: [NSLocalizedDescriptionKey: "千问转写子任务失败：\(subMsg)"])
                    }
                }
                throw NSError(domain: "QwenASR", code: -4,
                              userInfo: [NSLocalizedDescriptionKey: "任务已完成但未返回结果链接"])
            case "FAILED", "CANCELED":
                let msg = (output["message"] as? String) ?? (output["code"] as? String) ?? taskStatus
                throw NSError(domain: "QwenASR", code: -5,
                              userInfo: [NSLocalizedDescriptionKey: "千问转写任务失败：\(msg)"])
            default:
                try await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
        throw NSError(domain: "QwenASR", code: -6,
                      userInfo: [NSLocalizedDescriptionKey: "千问长音频转写超时，请稍后重试"])
    }

    private func fetchAndParseTranscriptionResult(from url: URL) async throws -> (segments: [TranscriptSegment], detectedLanguage: String?) {
        let (data, response) = try await URLSession.shared.data(from: url)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "QwenASR", code: status,
                          userInfo: [NSLocalizedDescriptionKey: "拉取转写结果失败（HTTP \(status)）"])
        }

        var segments: [TranscriptSegment] = []
        var detectedLang: String?

        if let transcripts = json["transcripts"] as? [[String: Any]] {
            // 统一规范 speaker_id 映射为「说话人 1、2…」
            var speakerIndexMap: [String: Int] = [:]
            func speakerName(from sentence: [String: Any]) -> String {
                guard let rawID = sentence["speaker_id"] else { return "" }
                let key = "\(rawID)"
                guard !key.isEmpty, key != "<null>" else { return "" }
                if let existing = speakerIndexMap[key] {
                    return "说话人 \(existing)"
                }
                let nextIdx = speakerIndexMap.count + 1
                speakerIndexMap[key] = nextIdx
                return "说话人 \(nextIdx)"
            }

            for transcript in transcripts {
                if let sentences = transcript["sentences"] as? [[String: Any]], !sentences.isEmpty {
                    for s in sentences {
                        guard let text = (s["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                              !text.isEmpty else { continue }
                        let beginMs = (s["begin_time"] as? NSNumber)?.doubleValue ?? 0
                        let endMs = (s["end_time"] as? NSNumber)?.doubleValue ?? (beginMs + 1000)
                        segments.append(TranscriptSegment(
                            startTime: beginMs / 1000.0,
                            endTime: max(endMs / 1000.0, beginMs / 1000.0 + 0.1),
                            text: text,
                            speakerLabel: speakerName(from: s)
                        ))
                    }
                } else if let text = (transcript["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !text.isEmpty {
                    let durMs = ((json["properties"] as? [String: Any])?["original_duration_in_milliseconds"] as? NSNumber)?.doubleValue ?? 10000
                    segments.append(contentsOf: Self.splitTextIntoTimedSegments(text, start: 0, end: durMs / 1000.0))
                }
                if detectedLang == nil, let lang = transcript["language"] as? String {
                    detectedLang = Self.normalizeBackLanguageCode(lang)
                }
            }
        }

        if segments.isEmpty {
            return ([TranscriptSegment(startTime: 0, endTime: 1, text: "（未识别到语音）")], detectedLang)
        }
        return (segments.sorted { $0.startTime < $1.startTime }, detectedLang)
    }

    // MARK: - 音频编码与文本辅助工具

    private static func encodeWAV16kMono(samples: [Float]) -> Data {
        let sampleRate: UInt32 = 16000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let dataSize = UInt32(samples.count * 2)
        let chunkSize = 36 + dataSize

        var data = Data(capacity: Int(44 + dataSize))
        func appendLE<T: FixedWidthInteger>(_ val: T) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: "RIFF".utf8)
        appendLE(chunkSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16)) // PCM chunk size
        appendLE(UInt16(1))  // PCM format
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8))
        appendLE(UInt16(channels * (bitsPerSample / 8)))
        appendLE(bitsPerSample)
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)

        for s in samples {
            let clamped = min(max(s, -1.0), 1.0)
            appendLE(Int16(clamped * 32767.0))
        }
        return data
    }

    private static func splitTextIntoTimedSegments(_ text: String, start: TimeInterval, end: TimeInterval) -> [TranscriptSegment] {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return [] }

        var sentences: [String] = []
        var buf = ""
        for ch in clean {
            buf.append(ch)
            if "。！？.!?".contains(ch) {
                let t = buf.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { sentences.append(t) }
                buf = ""
            }
        }
        let tail = buf.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { sentences.append(tail) }

        if sentences.isEmpty { return [] }
        let span = max(end - start, Double(sentences.count) * 0.5)
        let totalChars = max(sentences.reduce(0) { $0 + $1.count }, 1)

        var result: [TranscriptSegment] = []
        var cursor = start
        for s in sentences {
            let ratio = Double(s.count) / Double(totalChars)
            let segEnd = min(end, cursor + max(span * ratio, 0.3))
            result.append(TranscriptSegment(startTime: cursor, endTime: max(segEnd, cursor + 0.1), text: s))
            cursor = segEnd
        }
        return result
    }

    private static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for s in samples { sum += s * s }
        return sqrt(sum / Float(samples.count))
    }

    private static func isLegacyQwen3ASRModel(_ model: String) -> Bool {
        model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("qwen3-")
    }

    private static func qwenLanguageParam(for code: String) -> String? {
        switch code.lowercased() {
        case "auto": return nil
        case "zh", "zh-hans", "zh-cn", "cmn", "zh-hant", "zh-tw", "zh-hk": return "zh"
        case "yue": return "yue"
        case "en": return "en"
        case "ja", "ja-hira", "ja-kana": return "ja"
        case "ko": return "ko"
        case "fr": return "fr"
        case "de": return "de"
        case "es": return "es"
        case "it": return "it"
        case "pt": return "pt"
        case "ru": return "ru"
        case "ar": return "ar"
        default: return nil
        }
    }

    private static func normalizeBackLanguageCode(_ lang: String) -> String {
        switch lang.lowercased() {
        case "zh", "zh-cn", "cmn": return "zh-Hans"
        case "zh-tw", "zh-hk": return "zh-Hant"
        default: return lang
        }
    }

    private static func parseRetryAfter(_ response: HTTPURLResponse?) -> TimeInterval? {
        guard let raw = response?.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespacesAndNewlines),
              let seconds = TimeInterval(raw), seconds > 0 else {
            return nil
        }
        return seconds
    }

    private static func dashScopeError(status: Int, data: Data, json: [String: Any]?, retryAfter: TimeInterval? = nil) -> NSError {
        let code = (json?["code"] as? String) ?? ""
        let message = (json?["message"] as? String)
            ?? (String(data: data.prefix(300), encoding: .utf8) ?? "无返回内容")
        let prefix = status > 0 ? "DashScope HTTP \(status)" : "DashScope 请求异常"
        let codePart = code.isEmpty ? "" : " [\(code)]"
        var info: [String: Any] = [NSLocalizedDescriptionKey: "\(prefix)\(codePart)：\(message)"]
        if let retryAfter {
            info["RetryAfterSeconds"] = retryAfter
        }
        return NSError(domain: "QwenASR", code: status, userInfo: info)
    }
}
