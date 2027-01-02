import Foundation
import Combine

/// 录音实时转写预览：tinyasr_session_* 流式识别，边录边按时间分段出字。
/// 选「自动识别」时等攒够有效人声或达上限后再用 TinyLID 定语种，再把攒的音频回放进会话。
/// 原生调用全部走一条串行队列，不阻塞录音 tap 和界面。
@MainActor
final class LiveTranscriptionService: ObservableObject {
    struct LiveSegment: Identifiable, Equatable, Sendable {
        let id: UUID
        var startTime: TimeInterval
        var endTime: TimeInterval
        var text: String

        init(id: UUID = UUID(), startTime: TimeInterval, endTime: TimeInterval, text: String) {
            self.id = id
            self.startTime = startTime
            self.endTime = endTime
            self.text = text
        }
    }

    @Published var segments: [LiveSegment] = []
    @Published var partialSegment: LiveSegment?
    @Published var statusText = ""
    @Published var detectedLanguage: String?

    var displayText: String {
        let committed = segments.map { "[\(formatTime($0.startTime))] \($0.text)" }.joined(separator: "\n")
        let partial = partialSegment.map { "[\(formatTime($0.startTime))] \($0.text)" } ?? ""
        let joined = [committed, partial].filter { !$0.isEmpty }.joined(separator: "\n")
        return joined.isEmpty ? statusText : joined
    }

    private let core = LiveCore()

    /// languageCode 为具体代码（如 zh-Hans / en）或 "auto"。
    func start(languageCode: String, modelManager: ModelDownloadManager) {
        segments = []
        partialSegment = nil
        detectedLanguage = nil
        let downloaded = OfflineModelID.languagePacks.filter { modelManager.isDownloaded($0) }
        let vadReady = modelManager.isDownloaded(.vad)
        let lidReady = modelManager.isDownloaded(.lid)
        let dir = modelManager.modelsDirectory

        if languageCode == "auto" {
            if downloaded.count == 1, downloaded[0].rawValue == "zh" {
                // 只有中文包时直接用简体中文，避免 TinyLID 误识别或丢失前 3 秒上下文
                statusText = "正在聆听（简体中文）…"
                detectedLanguage = "zh-Hans"
                core.start(modelDirectory: dir, pack: downloaded[0], languageCode: "zh-Hans", onEvent: makeEventRelay())
                return
            }
            guard lidReady else {
                statusText = "自动识别需要先在设置下载 TinyLID 语种识别模型；录音照常，结束后转写。"
                return
            }
            guard vadReady, !downloaded.isEmpty else {
                statusText = "还没有已下载的语言模型，请先在设置下载；录音照常，结束后转写。"
                return
            }
            statusText = "正在聆听，自动识别语种中…"
            core.startAuto(modelDirectory: dir, downloadedPacks: downloaded, onEvent: makeEventRelay())
            return
        }

        guard let pack = OfflineModelID.pack(forLanguageCode: languageCode) else {
            statusText = "这个语种还没有对应语言包；录音照常，结束后转写。"
            return
        }
        guard modelManager.isDownloaded(pack) else {
            statusText = "「\(pack.title)」还没下载，请先在设置下载；录音照常，结束后转写。"
            return
        }
        guard vadReady else {
            statusText = "Silero-VAD 还没下载，请先在设置下载；录音照常，结束后转写。"
            return
        }
        statusText = "正在聆听…"
        core.start(modelDirectory: dir, pack: pack, languageCode: languageCode, onEvent: makeEventRelay())
    }

    /// 由录音 tap 线程直接调用，内部切串行队列，不阻塞主线程与音频线程。
    nonisolated func feed(_ samples: [Float]) {
        core.feed(samples)
    }

    func finish() {
        core.finish(onEvent: makeEventRelay(), completion: nil)
    }

    /// 等待流式会话彻底刷完并释放 C 模型内存后，返回最终识别语种与已转写好的分段，
    /// 避免 TinyASR 引擎在录完音后又对整段音频重新从头转写一次。
    func finishAndWait() async -> (detectedLanguage: String?, segments: [LiveSegment]) {
        let relay = makeEventRelay()
        let core = self.core
        let service = self
        return await withCheckedContinuation { continuation in
            core.finish(onEvent: relay, completion: { detected, committed in
                Task { @MainActor in
                    if let detected {
                        service.detectedLanguage = detected
                    }
                    let partialTail = service.partialSegment.map { [$0] } ?? []
                    let merged: [LiveSegment]
                    if !committed.isEmpty {
                        merged = committed
                    } else if !service.segments.isEmpty {
                        merged = service.segments
                    } else {
                        merged = partialTail
                    }
                    service.segments = merged
                    service.partialSegment = nil
                    continuation.resume(returning: (service.detectedLanguage ?? detected, merged))
                }
            })
        }
    }

    private func makeEventRelay() -> @Sendable (LiveCore.Event) -> Void {
        let service = self
        return { [weak service] event in
            let target = service
            Task { @MainActor in
                target?.apply(event)
            }
        }
    }

    private func apply(_ event: LiveCore.Event) {
        switch event {
        case .updateCommitted(let newSegments):
            segments = newSegments
            partialSegment = nil
        case .partial(let seg):
            partialSegment = seg
        case .detected(let code):
            detectedLanguage = code
            statusText = "已识别语种：\(OfflineModelID.languageName(forCode: code))，正在聆听…"
        case .failed(let message):
            if segments.isEmpty, partialSegment == nil {
                statusText = message
            }
        }
    }
}

/// 原生会话核心（非主线程）。TINYASR_LINKED 时走真 C API，否则只报状态。
private final class LiveCore: @unchecked Sendable {
    typealias LiveSegment = LiveTranscriptionService.LiveSegment

    enum Event: Sendable {
        case updateCommitted([LiveSegment])
        case partial(LiveSegment?)
        case detected(String)
        case failed(String)
    }

    private let queue = DispatchQueue(label: "wensheng.live-asr", qos: .userInitiated)
    private var pending: [Float] = []
    private var onEvent: (@Sendable (Event) -> Void)?
    private var finished = false
    private var currentLanguageCode = "zh-Hans"
    private var finalizedSegments: [LiveSegment] = []
    private var activeTokens: [TinyASRBridge.ASRWordToken] = []

    #if TINYASR_LINKED
    private var models: OpaquePointer?
    private var session: OpaquePointer?
    // 自动识别状态
    private var autoBuffer: [Float] = []
    private var autoSpeechCount = 0
    private var autoContext: (dir: URL, packs: [OfflineModelID])?
    #endif

    func start(modelDirectory: URL, pack: OfflineModelID, languageCode: String,
               onEvent: @escaping @Sendable (Event) -> Void) {
        queue.async {
            self.resetLocked()
            self.onEvent = onEvent
            #if TINYASR_LINKED
            self.openSessionLocked(dir: modelDirectory, pack: pack, languageCode: languageCode)
            #else
            onEvent(.failed("真转写引擎未链接，实时预览不可用；录音照常，结束后转写。"))
            #endif
        }
    }

    func startAuto(modelDirectory: URL, downloadedPacks: [OfflineModelID],
                   onEvent: @escaping @Sendable (Event) -> Void) {
        queue.async {
            self.resetLocked()
            self.onEvent = onEvent
            #if TINYASR_LINKED
            self.autoBuffer = []
            self.autoSpeechCount = 0
            self.autoContext = (modelDirectory, downloadedPacks)
            #else
            onEvent(.failed("真转写引擎未链接，实时预览不可用；录音照常，结束后转写。"))
            #endif
        }
    }

    func feed(_ samples: [Float]) {
        queue.async {
            guard !self.finished else { return }
            #if TINYASR_LINKED
            if self.autoContext != nil {
                self.autoBuffer.append(contentsOf: samples)
                if Self.hasSpeechEnergy(samples) {
                    self.autoSpeechCount += samples.count
                }
                if (self.autoBuffer.count >= 16000 * 3 && self.autoSpeechCount >= 16000 * 2)
                    || self.autoBuffer.count >= 16000 * 10 {
                    _ = self.resolveAutoLocked()
                }
                return
            }
            guard self.session != nil else { return }
            self.pending.append(contentsOf: samples)
            while self.pending.count >= 5120 {
                let chunk = Array(self.pending.prefix(5120))
                self.pending.removeFirst(5120)
                self.pushLocked(chunk)
            }
            #endif
        }
    }

    func finish(onEvent: @escaping @Sendable (Event) -> Void, completion: (@Sendable (String?, [LiveSegment]) -> Void)?) {
        queue.async {
            self.onEvent = onEvent
            self.finished = true
            var detected: String?
            var committedSnapshot: [LiveSegment] = []
            #if TINYASR_LINKED
            if self.autoContext != nil {
                detected = self.resolveAutoLocked()
            }
            if let session = self.session {
                if !self.pending.isEmpty {
                    self.pushLocked(self.pending)
                    self.pending = []
                }
                if let raw = tinyasr_session_finish(session) {
                    self.emitLocked(String(cString: raw))
                }
            }
            let tailSegs = self.activeTokens.isEmpty ? [] : TinyASRBridge.groupWords(self.activeTokens).map {
                LiveSegment(startTime: $0.start, endTime: $0.end, text: $0.text)
            }
            committedSnapshot = self.finalizedSegments + tailSegs
            self.teardownLocked()
            #endif
            completion?(detected, committedSnapshot)
        }
    }

    private func resetLocked() {
        finished = false
        currentLanguageCode = "zh-Hans"
        pending = []
        finalizedSegments = []
        activeTokens = []
        #if TINYASR_LINKED
        autoBuffer = []
        autoSpeechCount = 0
        autoContext = nil
        teardownLocked()
        #endif
    }

    #if TINYASR_LINKED
    private static func hasSpeechEnergy(_ samples: [Float]) -> Bool {
        guard !samples.isEmpty else { return false }
        var sum: Float = 0
        for s in samples { sum += s * s }
        return sqrt(sum / Float(samples.count)) > 0.015
    }

    private func teardownLocked() {
        if let session { tinyasr_session_free(session) }
        session = nil
        if let models { tinyasr_free(models) }
        models = nil
    }

    private func openSessionLocked(dir: URL, pack: OfflineModelID, languageCode: String) {
        currentLanguageCode = languageCode
        let modelPath = dir.appendingPathComponent(pack.localFileName).path
        let vadPath = dir.appendingPathComponent(OfflineModelID.vad.localFileName).path
        var err = [CChar](repeating: 0, count: 512)
        guard let loaded = tinyasr_load_file(modelPath, vadPath, &err, err.count) else {
            onEvent?(.failed("实时预览模型加载失败：\(String(cString: err))；录音照常，结束后转写。"))
            return
        }
        models = loaded
        let threads = UInt32(min(4, max(2, ProcessInfo.processInfo.activeProcessorCount / 2)))
        tinyasr_set_threads(loaded, threads)
        var sessionErr = [CChar](repeating: 0, count: 512)
        guard let opened = tinyasr_session_new(loaded, languageCode, nil, 0, 0, &sessionErr, sessionErr.count) else {
            onEvent?(.failed("实时预览启动失败（\(languageCode)）：\(String(cString: sessionErr))；录音照常，结束后转写。"))
            teardownLocked()
            return
        }
        session = opened
    }

    @discardableResult
    private func resolveAutoLocked() -> String? {
        guard let context = autoContext else { return nil }
        let buffer = autoBuffer
        autoBuffer = []
        autoSpeechCount = 0
        autoContext = nil

        let candidates = context.packs.flatMap { $0.languages.map { $0.code } }
        let detected = TinyASRBridge.detectLanguage(
            samples: Array(buffer.prefix(16000 * 30)),
            candidates: candidates,
            modelDirectory: context.dir
        )
        let code = detected ?? context.packs.first?.languages.first?.code ?? "zh-Hans"
        guard let pack = OfflineModelID.pack(forLanguageCode: code),
              context.packs.contains(pack) else {
            onEvent?(.failed("自动识别的语种没有已下载语言包；录音照常，结束后转写。"))
            return detected
        }
        onEvent?(.detected(code))
        openSessionLocked(dir: context.dir, pack: pack, languageCode: code)
        pending.append(contentsOf: buffer)
        while pending.count >= 5120 {
            let chunk = Array(pending.prefix(5120))
            pending.removeFirst(5120)
            pushLocked(chunk)
        }
        return code
    }

    private func pushLocked(_ chunk: [Float]) {
        guard let session else { return }
        var enhanced = chunk
        TinyASRBridge.enhanceSpeechPCM(&enhanced, maxGain: 3.5)
        let raw: UnsafePointer<CChar>? = enhanced.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return nil }
            return tinyasr_session_push(session, base, buffer.count)
        }
        if let raw {
            emitLocked(String(cString: raw))
        }
    }

    private func filterLiveWords(_ words: [TinyASRBridge.ASRWordToken]) -> [TinyASRBridge.ASRWordToken] {
        var filteredTokens = words
        if !filteredTokens.isEmpty {
            let candidate = filteredTokens.reduce(into: "") { TinyASRBridge.appendWord($1.text, join: $1.join, to: &$0) }
            let dur = (filteredTokens.last?.end ?? 0) - (filteredTokens.first?.start ?? 0)
            if TinyASRBridge.isNoiseHallucination(candidate, duration: dur, languageCode: currentLanguageCode)
                || isLikelyLiveDrift(candidate, duration: dur) {
                filteredTokens = []
            }
        }
        return filteredTokens
    }

    private func isLikelyLiveDrift(_ text: String, duration: TimeInterval) -> Bool {
        guard TinyASRBridge.isChineseLanguageCode(currentLanguageCode),
              !TinyASRBridge.containsCJK(text) else {
            return false
        }
        let words = text.split(whereSeparator: { $0.isWhitespace }).count
        let hasChineseHistory = finalizedSegments.contains { TinyASRBridge.containsCJK($0.text) }
        return (hasChineseHistory && words >= 2 && duration <= 10.0) || (words == 1 && duration <= 2.5)
    }

    private func emitLocked(_ json: String) {
        guard let data = json.data(using: .utf8),
              let events = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return
        }
        for event in events {
            switch event["type"] as? String {
            case "commit":
                let rawWords = TinyASRBridge.parseWordTokens(from: event["words"] as? [[String: Any]] ?? [])
                let words = filterLiveWords(rawWords)
                if !words.isEmpty {
                    activeTokens.append(contentsOf: words)
                    let grouped = TinyASRBridge.groupWords(activeTokens)
                    if grouped.count > 1 {
                        for seg in grouped.dropLast() {
                            finalizedSegments.append(LiveSegment(startTime: seg.start, endTime: seg.end, text: seg.text))
                        }
                        if let lastStart = grouped.last?.start {
                            activeTokens = activeTokens.filter { $0.start >= lastStart - 0.001 }
                        }
                    }
                    if let lastSeg = grouped.last,
                       let lastTok = activeTokens.last,
                       lastTok.text.hasSuffix("。") || lastTok.text.hasSuffix("！") || lastTok.text.hasSuffix("？")
                        || lastTok.text.hasSuffix(".") || lastTok.text.hasSuffix("!") || lastTok.text.hasSuffix("?")
                        || (lastTok.end - lastSeg.start > 20) {
                        finalizedSegments.append(LiveSegment(startTime: lastSeg.start, endTime: lastSeg.end, text: lastSeg.text))
                        activeTokens = []
                    }
                    let tailSegs = activeTokens.isEmpty ? [] : TinyASRBridge.groupWords(activeTokens).map {
                        LiveSegment(startTime: $0.start, endTime: $0.end, text: $0.text)
                    }
                    onEvent?(.updateCommitted(finalizedSegments + tailSegs))
                }
            case "replace":
                finalizedSegments = []
                activeTokens = filterLiveWords(TinyASRBridge.parseWordTokens(from: event["words"] as? [[String: Any]] ?? []))
                let segs = TinyASRBridge.groupWords(activeTokens).map {
                    LiveSegment(startTime: $0.start, endTime: $0.end, text: $0.text)
                }
                onEvent?(.updateCommitted(segs))
            case "partial":
                let open = TinyASRBridge.parseWordTokens(from: event["open"] as? [[String: Any]] ?? [])
                let tail = TinyASRBridge.parseWordTokens(from: event["tail"] as? [[String: Any]] ?? [])
                let combined = open + tail
                if combined.isEmpty {
                    onEvent?(.partial(nil))
                } else {
                    var text = ""
                    for token in combined {
                        TinyASRBridge.appendWord(token.text, join: token.join, to: &text)
                    }
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let dur = (combined.last?.end ?? 0) - (combined.first?.start ?? 0)
                    if trimmed.isEmpty
                        || TinyASRBridge.isNoiseHallucination(trimmed, duration: dur, languageCode: currentLanguageCode)
                        || isLikelyLiveDrift(trimmed, duration: dur) {
                        onEvent?(.partial(nil))
                    } else {
                        let start = combined.first?.start ?? activeTokens.last?.end ?? finalizedSegments.last?.endTime ?? 0
                        let end = combined.last?.end ?? start
                        onEvent?(.partial(LiveSegment(startTime: start, endTime: end, text: trimmed)))
                    }
                }
            default:
                break
            }
        }
    }
    #endif
}
