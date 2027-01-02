import Foundation
import AVFoundation
import Compression

/// TinyASR 桥接层。TINYASR_LINKED 时走上游真实 C API（dkaraush/tinyasr）：
/// tinyasr_load_file 加载解压后的 zh.tzf + silero_vad.onnx，
/// tinyasr_file_new 单语言识别，流式喂入 16kHz 单声道 float，
/// finish 后用 tinyasr_file_next 逐段读 JSON。
/// 没链接 libtinyasr.a 时保留备用引擎，保证界面能先跑起来。
final class TinyASRBridge {
    static let shared = TinyASRBridge()
    private init() {}

    struct ASRWordToken: Sendable {
        let text: String
        let start: Double
        let end: Double
        let join: Bool
    }

    struct ASRSegment: Sendable {
        let start: Double
        let end: Double
        let text: String
    }

    /// TinyLID/VAD 模型字节缓存：全部状态收进带锁盒子，
    /// 避免静态可变存储在 Swift 6 并发检查下报错。
    private final class ModelBytesCache: @unchecked Sendable {
        private let lock = NSLock()
        private var lidPath: String?
        private var lidData: Data?
        private var vadPath: String?
        private var vadData: Data?

        func bytes(path: URL, isLID: Bool) -> Data? {
            lock.lock()
            defer { lock.unlock() }
            if isLID {
                if lidPath == path.path, let data = lidData { return data }
                guard let data = try? Data(contentsOf: path), !data.isEmpty else { return nil }
                lidPath = path.path
                lidData = data
                return data
            } else {
                if vadPath == path.path, let data = vadData { return data }
                guard let data = try? Data(contentsOf: path), !data.isEmpty else { return nil }
                vadPath = path.path
                vadData = data
                return data
            }
        }
    }

    private static let modelBytesCache = ModelBytesCache()

    /// AVAudioConverter 输入闭包用的带锁 EOF 标记，
    /// 避免闭包捕获并修改局部 var / 跨线程读写属性。
    final class EOFBox: @unchecked Sendable {
        private let lock = NSLock()
        private var reachedEOF = false
        var isEOF: Bool {
            lock.lock()
            defer { lock.unlock() }
            return reachedEOF
        }
        func markEOF() {
            lock.lock()
            defer { lock.unlock() }
            reachedEOF = true
        }
    }

    /// 流式语音预处理：去直流偏置 + 自适应软增益，改善远场/小声中文识别率与 VAD 灵敏度。
    static func enhanceSpeechPCM(_ samples: inout [Float], maxGain: Float = 5.0) {
        guard !samples.isEmpty else { return }
        var mean: Float = 0
        var sumSq: Float = 0
        var peak: Float = 0
        for s in samples {
            mean += s
        }
        mean /= Float(samples.count)

        for i in samples.indices {
            let centered = samples[i] - mean
            samples[i] = centered
            let absVal = abs(centered)
            if absVal > peak { peak = absVal }
            sumSq += centered * centered
        }
        let rms = sqrt(sumSq / Float(samples.count))
        // 纯静音与轻微呼吸底噪（RMS < 0.006）不放大，避免把环境底噪抬成误触发（如起音“Hello”）
        guard rms > 0.006, peak > 0.015 else { return }

        let targetRMS: Float = 0.08
        let targetPeak: Float = 0.75
        let gainByRMS = targetRMS / rms
        let gainByPeak = targetPeak / peak
        let gain = min(maxGain, max(1.0, min(gainByRMS, gainByPeak)))
        guard gain > 1.05 else { return }

        for i in samples.indices {
            let scaled = samples[i] * gain
            // 软限幅防止爆音削波
            samples[i] = scaled > 0.95 || scaled < -0.95 ? tanh(scaled) : scaled
        }
    }

    /// 统一的词拼接逻辑（英文字母/数字间自动补空格，中文/标点尊重 join 标记）。
    static func appendWord(_ word: String, join: Bool, to text: inout String) {
        if !text.isEmpty, !join,
           let last = text.last, last.isASCII, last.isLetter || last.isNumber,
           let first = word.first, first.isASCII, first.isLetter || first.isNumber {
            text += " "
        }
        text += word
    }

    static func parseWordTokens(from json: String) -> [ASRWordToken] {
        guard let data = json.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return parseWordTokens(from: array)
    }

    static func parseWordTokens(from items: [[String: Any]]) -> [ASRWordToken] {
        items.compactMap { item in
            guard let text = item["text"] as? String, !text.isEmpty else { return nil }
            let start = (item["start"] as? NSNumber)?.doubleValue ?? 0
            let end = (item["end"] as? NSNumber)?.doubleValue ?? start
            let join = (item["join"] as? NSNumber)?.boolValue ?? false
            return ASRWordToken(text: text, start: start, end: end, join: join)
        }
    }

    /// 统一的逐词成段逻辑（供实时预览和离线转写共用）：句末标点、停顿超过 1.5 秒或段长超过 20 秒断段。
    static func groupWords(_ words: [ASRWordToken]) -> [ASRSegment] {
        var segments: [ASRSegment] = []
        var currentText = ""
        var currentStart: Double?
        var currentEnd: Double = 0
        var previousEnd: Double?

        func flush() {
            let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            if let start = currentStart, !text.isEmpty {
                segments.append(ASRSegment(start: start, end: max(currentEnd, start), text: text))
            }
            currentText = ""
            currentStart = nil
        }

        for word in words {
            if let prev = previousEnd, word.start - prev > 1.5, currentStart != nil {
                flush()
            }
            if currentStart == nil { currentStart = word.start }

            appendWord(word.text, join: word.join, to: &currentText)
            currentEnd = word.end
            previousEnd = word.end

            let sentenceEnd = word.text.hasSuffix("。") || word.text.hasSuffix("！") || word.text.hasSuffix("？")
                || word.text.hasSuffix(".") || word.text.hasSuffix("!") || word.text.hasSuffix("?")
            if let start = currentStart, sentenceEnd || (word.end - start > 20) {
                flush()
            }
        }
        flush()
        return segments
    }

    /// 返回逐字稿和实际使用的语言代码（自动识别时是 TinyLID 定下的语种）。
    func transcribe(audioURL: URL, languageCode: String, modelDirectory: URL, highAccuracyBeam: Bool = true) async throws -> (segments: [TranscriptSegment], detectedLanguage: String?) {
        #if TINYASR_LINKED
        var effectiveCode = Self.tinyASRLanguageCode(for: languageCode)
        var detected: String? = nil
        if languageCode == "auto" {
            let downloadedPacks = OfflineModelID.languagePacks.filter {
                FileManager.default.fileExists(atPath: modelDirectory.appendingPathComponent($0.localFileName).path)
            }
            guard !downloadedPacks.isEmpty else {
                throw NSError(domain: "TinyASR", code: -3,
                              userInfo: [NSLocalizedDescriptionKey: "还没有已下载的语言模型，请先在设置下载"])
            }
            // 只下载了中文单包时直接走简体中文，避免 TinyLID 误判成繁体或消耗额外时间。
            if downloadedPacks.count == 1, downloadedPacks[0].rawValue == "zh" {
                effectiveCode = "zh-Hans"
                detected = "zh-Hans"
            } else {
                let candidates = downloadedPacks.flatMap { $0.languages.map { $0.code } }
                var lidSamples = try await Task.detached(priority: .userInitiated) {
                    try Self.loadPCM16kPrefix(url: audioURL, maxSamples: 16000 * 30)
                }.value
                guard !lidSamples.isEmpty else {
                    throw NSError(domain: "TinyASR", code: -2,
                                  userInfo: [NSLocalizedDescriptionKey: "音频解码为空，无法转写"])
                }
                Self.enhanceSpeechPCM(&lidSamples, maxGain: 4.0)
                let preparedSamples = lidSamples
                let found = await Task.detached(priority: .userInitiated) {
                    Self.detectLanguage(samples: preparedSamples, candidates: candidates, modelDirectory: modelDirectory)
                }.value
                if let found, found == "zh-Hant", downloadedPacks.contains(where: { $0.rawValue == "zh" }) {
                    // 默认优先简体中文（除非用户手动指定繁体）
                    effectiveCode = "zh-Hans"
                } else {
                    effectiveCode = found ?? downloadedPacks[0].languages[0].code
                }
                detected = effectiveCode
            }
        }
        guard let pack = OfflineModelID.pack(forLanguageCode: effectiveCode) else {
            throw NSError(domain: "TinyASR", code: -3,
                          userInfo: [NSLocalizedDescriptionKey: "语种 \(effectiveCode) 没有对应语言包"])
        }
        let lang = effectiveCode
        let modelPath = modelDirectory.appendingPathComponent(pack.localFileName).path
        let vadPath = modelDirectory.appendingPathComponent(OfflineModelID.vad.localFileName).path
        for path in [modelPath, vadPath] where !FileManager.default.fileExists(atPath: path) {
            throw NSError(domain: "TinyASR", code: -3,
                          userInfo: [NSLocalizedDescriptionKey: "模型文件缺失：\((path as NSString).lastPathComponent)，请先在设置里下载「\(pack.title)」和 VAD"])
        }

        let beam: UInt32 = highAccuracyBeam ? 8 : 0
        let (raw, totalSeconds) = try await Task.detached(priority: .userInitiated) { () throws -> ([ASRSegment], Double) in
            try Self.transcribeNativeStreaming(audioURL: audioURL, lang: lang, beam: beam, modelPath: modelPath, vadPath: vadPath)
        }.value

        if totalSeconds <= 0 {
            throw NSError(domain: "TinyASR", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "音频解码为空，无法转写"])
        }
        if raw.isEmpty {
            return ([TranscriptSegment(startTime: 0,
                                      endTime: totalSeconds,
                                      text: "（未识别到语音）")], detected)
        }
        let cleaned = Self.filterDriftedSegments(raw, languageCode: lang)
        if cleaned.isEmpty {
            return ([TranscriptSegment(startTime: 0,
                                      endTime: totalSeconds,
                                      text: "（未识别到语音）")], detected)
        }
        return (cleaned.map { TranscriptSegment(startTime: $0.start, endTime: $0.end, text: $0.text) }, detected)
        #else
        let preview = try Self.loadPCM16kPrefix(url: audioURL, maxSamples: 16000 * 30)
        guard !preview.isEmpty else {
            throw NSError(domain: "TinyASR", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "音频解码为空，无法转写"])
        }
        try await Task.sleep(nanoseconds: 800_000_000)
        let duration = max(Double(preview.count) / 16000.0, 10.0)
        return ([
            TranscriptSegment(startTime: 0, endTime: duration * 0.45, text: "（备用引擎）已完成 16kHz PCM 流式解码，真转写未链接。"),
            TranscriptSegment(startTime: duration * 0.45, endTime: duration, text: "通过 GitHub Actions 编译链接 libtinyasr.a 并下载模型后，这里输出 TinyASR 离线逐字稿。")
        ], nil)
        #endif
    }

    static func isChineseLanguageCode(_ code: String) -> Bool {
        let lower = code.lowercased()
        return lower == "zh" || lower.hasPrefix("zh-") || lower == "cmn"
    }

    static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
        }
    }

    private static let whisperSilenceHallucinations: Set<String> = [
        "hello", "hi", "hey", "you", "thank you", "thanks", "thanks for watching",
        "thank you for watching", "bye", "bye bye", "goodbye", "subtitle", "subtitles",
        "subscribe", "hmm", "uh", "um", "ah", "oh", "okay", "ok", "yes", "yeah",
        "谢谢", "谢谢观看", "再见", "嗯"
    ]

    /// 判断是否为静音/呼吸声引发的短幻觉词（如中文起音误判 "Hello。"）。
    static func isNoiseHallucination(_ text: String, duration: TimeInterval, languageCode: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let normalized = trimmed.lowercased()
            .trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
        if normalized.isEmpty { return true }

        if whisperSilenceHallucinations.contains(normalized) {
            if duration <= 3.5 || (isChineseLanguageCode(languageCode) && !containsCJK(trimmed)) {
                return true
            }
        }
        if isChineseLanguageCode(languageCode), !containsCJK(trimmed), duration <= 1.2, normalized.count <= 8 {
            return true
        }
        return false
    }

    /// 过滤中文录音中混入的 Whisper 静音幻觉或整句英文漂移（如 "I'm gonna get this one."）。
    static func filterDriftedSegments(_ segments: [ASRSegment], languageCode: String) -> [ASRSegment] {
        let stage1 = segments.filter { !isNoiseHallucination($0.text, duration: $0.end - $0.start, languageCode: languageCode) }
        guard isChineseLanguageCode(languageCode) else { return stage1 }

        let cjkCount = stage1.filter { containsCJK($0.text) }.count
        guard cjkCount >= 2 else { return stage1 }

        return stage1.filter { seg in
            if containsCJK(seg.text) { return true }
            let wordCount = seg.text.split(whereSeparator: { $0.isWhitespace }).count
            let segDuration = seg.end - seg.start
            // 在明确以中文为主的上下文中，剔除孤立纯英文会话漂移短句
            if wordCount >= 2 && segDuration <= 12.0 {
                return false
            }
            return true
        }
    }

    static func tinyASRLanguageCode(for code: String) -> String {
        switch code.lowercased() {
        case "zh", "zh-hans", "zh-cn", "cmn":
            return "zh-Hans"
        case "zh-hant", "zh-tw", "zh-hk":
            return "zh-Hant"
        case "ku":
            return "ku-Kurmanji"
        case "uz":
            return "uz-Latn"
        case "no", "nb":
            return "no-Bokmål"
        case "nn":
            return "no-Nynorsk"
        default:
            return code
        }
    }

    private static func cachedModelBytes(path: URL, isLID: Bool) -> Data? {
        modelBytesCache.bytes(path: path, isLID: isLID)
    }

    static func detectLanguage(samples: [Float], candidates: [String], modelDirectory: URL) -> String? {
        #if TINYASR_LINKED
        let lidPath = modelDirectory.appendingPathComponent(OfflineModelID.lid.localFileName)
        let vadPath = modelDirectory.appendingPathComponent(OfflineModelID.vad.localFileName)
        guard let lidData = cachedModelBytes(path: lidPath, isLID: true),
              let vadData = cachedModelBytes(path: vadPath, isLID: false),
              !samples.isEmpty else {
            return nil
        }
        let lid: OpaquePointer? = lidData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return nil }
            return tinylid_load(base.assumingMemoryBound(to: UInt8.self), lidData.count)
        }
        guard let lid else { return nil }
        defer { tinylid_free(lid) }
        vadData.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                _ = tinylid_set_vad(lid, base.assumingMemoryBound(to: UInt8.self), vadData.count)
            }
        }
        tinylid_set_threads(lid, UInt32(min(4, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))))
        var lang = [CChar](repeating: 0, count: 64)
        var prob: Float = 0
        let candidateString = candidates.isEmpty ? nil : candidates.joined(separator: ",")
        let ok: Int32 = samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return 0 }
            if let candidateString {
                return tinylid_detect(lid, base, buffer.count, candidateString, &lang, lang.count, &prob)
            }
            return tinylid_detect(lid, base, buffer.count, nil, &lang, lang.count, &prob)
        }
        guard ok == 1 else { return nil }
        let code = String(cString: lang)
        return code.isEmpty ? nil : tinyASRLanguageCode(for: code)
        #else
        return nil
        #endif
    }

    #if TINYASR_LINKED
    private static func transcribeNativeStreaming(audioURL: URL, lang: String, beam: UInt32, modelPath: String, vadPath: String) throws -> ([ASRSegment], Double) {
        var err = [CChar](repeating: 0, count: 512)
        guard let models = tinyasr_load_file(modelPath, vadPath, &err, err.count) else {
            throw NSError(domain: "TinyASR", code: -4,
                          userInfo: [NSLocalizedDescriptionKey: "模型加载失败：\(String(cString: err))"])
        }
        defer { tinyasr_free(models) }

        let threads = UInt32(min(4, max(2, ProcessInfo.processInfo.activeProcessorCount / 2)))
        tinyasr_set_threads(models, threads)

        var fileErr = [CChar](repeating: 0, count: 512)
        guard let file = tinyasr_file_new(models, lang, beam, &fileErr, fileErr.count) else {
            throw NSError(domain: "TinyASR", code: -5,
                          userInfo: [NSLocalizedDescriptionKey: "转写初始化失败（\(lang)）：\(String(cString: fileErr))"])
        }
        defer { tinyasr_file_free(file) }

        var words: [ASRWordToken] = []

        func drain() {
            while let raw = tinyasr_file_next(file) {
                let json = String(cString: raw)
                words.append(contentsOf: parseWordTokens(from: json))
            }
        }

        var totalSamples = 0
        try streamPCM16kMono(url: audioURL) { chunk in
            guard chunk.count > 0 else { return }
            var enhanced = Array(chunk)
            enhanceSpeechPCM(&enhanced, maxGain: 5.0)
            totalSamples += enhanced.count
            enhanced.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    tinyasr_file_push(file, base, buf.count)
                }
            }
            drain()
        }
        tinyasr_file_finish(file)
        drain()

        return (groupWords(words), Double(totalSamples) / 16000.0)
    }
    #endif

    private static func loadPCM16kPrefix(url: URL, maxSamples: Int) throws -> [Float] {
        var result: [Float] = []
        result.reserveCapacity(min(maxSamples, 16000 * 30))
        try streamPCM16kMono(url: url, maxSamples: maxSamples) { chunk in
            result.append(contentsOf: chunk)
        }
        return result
    }

    static func extractWaveformPreview(url: URL, targetPoints: Int = 240) -> [Float] {
        var blockLevels: [Float] = []
        let bucketSamples = 1600
        var accSum: Float = 0
        var accCount = 0
        try? streamPCM16kMono(url: url, maxSamples: 16000 * 600) { chunk in
            for sample in chunk {
                accSum += sample * sample
                accCount += 1
                if accCount >= bucketSamples {
                    let rms = sqrt(accSum / Float(accCount))
                    blockLevels.append(min(max(rms * 8, 0.05), 1.0))
                    accSum = 0
                    accCount = 0
                }
            }
        }
        guard !blockLevels.isEmpty else { return [] }
        if blockLevels.count <= targetPoints { return blockLevels }
        let strideStep = Double(blockLevels.count) / Double(targetPoints)
        return (0..<targetPoints).map { idx in
            let pos = min(blockLevels.count - 1, Int(Double(idx) * strideStep))
            return blockLevels[pos]
        }
    }

    /// 按窗口大小按需流式吐出 16kHz Float PCM，供长音频分段识别使用，避免 2 小时音频整段入内存。
    /// 串行使用（每次 await 一个窗口），标 @unchecked Sendable 供 Task.detached 捕获。
    final class PCMWindowReader: @unchecked Sendable {
        private var reader: AVAssetReader?
        private var output: AVAssetReaderAudioMixOutput?
        private var fallbackFile: AVAudioFile?
        private var fallbackConverter: AVAudioConverter?
        private var fallbackInBuf: AVAudioPCMBuffer?
        private var fallbackOutBuf: AVAudioPCMBuffer?
        private let fallbackEOF = EOFBox()
        private var remainder: [Float] = []
        private var scratch: [Float] = []

        init?(url: URL) {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let asset = AVURLAsset(url: url)
            let tracks = asset.tracks(withMediaType: .audio)
            if !tracks.isEmpty,
               let r = try? AVAssetReader(asset: asset) {
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: 16000,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 32,
                    AVLinearPCMIsFloatKey: true,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false
                ]
                let out = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: settings)
                out.alwaysCopiesSampleData = false
                if r.canAdd(out) {
                    r.add(out)
                    if r.startReading() {
                        self.reader = r
                        self.output = out
                        return
                    }
                }
            }

            // 回退 AVAudioFile
            if let file = try? AVAudioFile(forReading: url),
               let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
               let conv = AVAudioConverter(from: file.processingFormat, to: target),
               let inBuf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096),
               let outBuf = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 4096) {
                self.fallbackFile = file
                self.fallbackConverter = conv
                self.fallbackInBuf = inBuf
                self.fallbackOutBuf = outBuf
                return
            }
            return nil
        }

        func nextWindow(maxSamples: Int) -> [Float]? {
            var window: [Float] = []
            window.reserveCapacity(min(maxSamples, 16000 * 60))

            if !remainder.isEmpty {
                let take = min(maxSamples, remainder.count)
                window.append(contentsOf: remainder.prefix(take))
                remainder.removeFirst(take)
                if window.count >= maxSamples { return window }
            }

            if let reader, let output {
                while window.count < maxSamples && reader.status == .reading {
                    guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
                    defer { CMSampleBufferInvalidate(sampleBuffer) }
                    guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
                    let totalFloats = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
                    guard totalFloats > 0 else { continue }
                    if scratch.count < totalFloats {
                        scratch = [Float](repeating: 0, count: totalFloats)
                    }
                    let status = scratch.withUnsafeMutableBytes { rawBuf in
                        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: totalFloats * MemoryLayout<Float>.size, destination: rawBuf.baseAddress!)
                    }
                    if status == kCMBlockBufferNoErr {
                        let need = maxSamples - window.count
                        let take = min(need, totalFloats)
                        window.append(contentsOf: scratch.prefix(take))
                        if totalFloats > take {
                            remainder.append(contentsOf: scratch[take..<totalFloats])
                        }
                    }
                }
            } else if let file = fallbackFile, let conv = fallbackConverter, let inBuf = fallbackInBuf, let outBuf = fallbackOutBuf {
                while window.count < maxSamples && !fallbackEOF.isEOF {
                    outBuf.frameLength = 0
                    var err: NSError?
                    let eofBox = fallbackEOF
                    let status = conv.convert(to: outBuf, error: &err) { _, outStatus in
                        if eofBox.isEOF {
                            outStatus.pointee = .endOfStream
                            return nil
                        }
                        inBuf.frameLength = 0
                        do {
                            try file.read(into: inBuf)
                            if inBuf.frameLength > 0 {
                                outStatus.pointee = .haveData
                                return inBuf
                            } else {
                                eofBox.markEOF()
                                outStatus.pointee = .endOfStream
                                return nil
                            }
                        } catch {
                            eofBox.markEOF()
                            outStatus.pointee = .endOfStream
                            return nil
                        }
                    }
                    if outBuf.frameLength > 0, let ptr = outBuf.floatChannelData?[0] {
                        let totalFloats = Int(outBuf.frameLength)
                        let need = maxSamples - window.count
                        let take = min(need, totalFloats)
                        window.append(contentsOf: UnsafeBufferPointer(start: ptr, count: take))
                        if totalFloats > take {
                            remainder.append(contentsOf: UnsafeBufferPointer(start: ptr + take, count: totalFloats - take))
                        }
                    }
                    if status == .error || status == .endOfStream { break }
                }
            }

            return window.isEmpty ? nil : window
        }
    }

    static func streamPCM16kMono(
        url: URL,
        maxSamples: Int? = nil,
        onChunk: (UnsafeBufferPointer<Float>) -> Void
    ) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        if (try? streamWithAssetReader(url: url, maxSamples: maxSamples, onChunk: onChunk)) == true {
            return
        }
        try streamWithAudioFile(url: url, maxSamples: maxSamples, onChunk: onChunk)
    }

    private static func streamWithAssetReader(
        url: URL,
        maxSamples: Int?,
        onChunk: (UnsafeBufferPointer<Float>) -> Void
    ) throws -> Bool {
        let asset = AVURLAsset(url: url)
        let audioTracks = asset.tracks(withMediaType: .audio)
        guard !audioTracks.isEmpty else { return false }

        let reader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return false }
        reader.add(output)
        guard reader.startReading() else { return false }

        var delivered = 0
        var scratch: [Float] = []

        while reader.status == .reading {
            if let maxSamples, delivered >= maxSamples {
                reader.cancelReading()
                break
            }
            guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
            defer { CMSampleBufferInvalidate(sampleBuffer) }

            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let totalLength = CMBlockBufferGetDataLength(blockBuffer)
            let totalFloats = totalLength / MemoryLayout<Float>.size
            guard totalFloats > 0 else { continue }

            let count = maxSamples.map { min(totalFloats, $0 - delivered) } ?? totalFloats
            guard count > 0 else { continue }

            if scratch.count < count {
                scratch = [Float](repeating: 0, count: count)
            }
            let copyBytes = count * MemoryLayout<Float>.size
            let status = scratch.withUnsafeMutableBytes { rawBuf in
                CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: copyBytes, destination: rawBuf.baseAddress!)
            }
            if status == kCMBlockBufferNoErr {
                scratch.withUnsafeBufferPointer { buf in
                    if let base = buf.baseAddress {
                        onChunk(UnsafeBufferPointer(start: base, count: count))
                    }
                }
                delivered += count
            }
        }

        if reader.status == .failed {
            return delivered > 0
        }
        return delivered > 0
    }

    private static func streamWithAudioFile(
        url: URL,
        maxSamples: Int?,
        onChunk: (UnsafeBufferPointer<Float>) -> Void
    ) throws {
        let file = try AVAudioFile(forReading: url)
        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: file.processingFormat, to: targetFormat),
              let inputBuffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096),
              let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 4096) else {
            return
        }

        let eofBox = EOFBox()
        var delivered = 0

        while !eofBox.isEOF {
            if let maxSamples, delivered >= maxSamples { break }
            outputBuffer.frameLength = 0
            var convError: NSError?

            let status = converter.convert(to: outputBuffer, error: &convError) { _, outStatus in
                if eofBox.isEOF {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                inputBuffer.frameLength = 0
                do {
                    try file.read(into: inputBuffer)
                    if inputBuffer.frameLength > 0 {
                        outStatus.pointee = .haveData
                        return inputBuffer
                    } else {
                        eofBox.markEOF()
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                } catch {
                    eofBox.markEOF()
                    outStatus.pointee = .endOfStream
                    return nil
                }
            }

            if outputBuffer.frameLength > 0, let ptr = outputBuffer.floatChannelData?[0] {
                var count = Int(outputBuffer.frameLength)
                if let maxSamples {
                    count = min(count, maxSamples - delivered)
                }
                if count > 0 {
                    onChunk(UnsafeBufferPointer(start: ptr, count: count))
                    delivered += count
                }
            }

            if status == .error {
                if let convError { throw convError }
                break
            }
            if status == .endOfStream {
                break
            }
        }
    }
}

/// 模型真下载：从 Hugging Face（或可选国内镜像）流式拉取 .gz，支持取消下载与流式 gzip 解压落盘。
@MainActor
final class ModelDownloadManager: ObservableObject {
    @Published var downloadedModels: Set<OfflineModelID> = []
    @Published var downloadingProgress: [OfflineModelID: Double] = [:]
    @Published var lastError: String?
    @Published var useMirror: Bool {
        didSet { UserDefaults.standard.set(useMirror, forKey: "model_use_hf_mirror") }
    }

    private var activeTasks: [OfflineModelID: URLSessionDownloadTask] = [:]

    init() {
        self.useMirror = UserDefaults.standard.bool(forKey: "model_use_hf_mirror")
        refreshDownloadedModels()
    }

    var modelsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("TinyASRModels", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func localURL(for model: OfflineModelID) -> URL {
        modelsDirectory.appendingPathComponent(model.localFileName)
    }

    func isDownloaded(_ model: OfflineModelID) -> Bool {
        let url = localURL(for: model)
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        return size > 0
    }

    func refreshDownloadedModels() {
        downloadedModels = Set(OfflineModelID.allCases.filter { isDownloaded($0) })
    }

    func totalModelSizeMB() -> Double {
        OfflineModelID.allCases.reduce(0) { sum, model in
            let size = (try? FileManager.default.attributesOfItem(atPath: localURL(for: model).path)[.size] as? NSNumber)?.doubleValue ?? 0
            return sum + size / 1_000_000
        }
    }

    func cancelDownload(_ model: OfflineModelID) {
        activeTasks[model]?.cancel()
        activeTasks.removeValue(forKey: model)
        downloadingProgress.removeValue(forKey: model)
    }

    func download(_ model: OfflineModelID) async {
        guard model.isAvailable, let url = model.downloadURL(useMirror: useMirror) else {
            lastError = "\(model.title) 下载地址缺失"
            return
        }
        guard !isDownloaded(model), downloadingProgress[model] == nil else { return }
        lastError = nil
        downloadingProgress[model] = 0

        do {
            let gzFileURL = try await Self.downloadToTempFile(
                from: url,
                onTaskCreated: { [weak self] task in
                    let manager = self
                    Task { @MainActor in
                        manager?.activeTasks[model] = task
                    }
                },
                onProgress: { [weak self] fraction in
                    let manager = self
                    Task { @MainActor in
                        if manager?.downloadingProgress[model] != nil {
                            manager?.downloadingProgress[model] = fraction * 0.9
                        }
                    }
                }
            )
            defer { try? FileManager.default.removeItem(at: gzFileURL) }

            activeTasks.removeValue(forKey: model)
            downloadingProgress[model] = 0.92
            let destURL = localURL(for: model)
            let tmpOutURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("wensheng-unzip-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmpOutURL) }

            let writtenBytes = try await Task.detached(priority: .userInitiated) {
                try Self.gunzipFile(from: gzFileURL, to: tmpOutURL)
            }.value
            guard writtenBytes > 0 else {
                throw NSError(domain: "ModelDownload", code: -1,
                              userInfo: [NSLocalizedDescriptionKey: "解压后文件为空"])
            }
            if FileManager.default.fileExists(atPath: destURL.path) {
                try FileManager.default.removeItem(at: destURL)
            }
            try FileManager.default.moveItem(at: tmpOutURL, to: destURL)

            downloadingProgress.removeValue(forKey: model)
            refreshDownloadedModels()
        } catch {
            activeTasks.removeValue(forKey: model)
            downloadingProgress.removeValue(forKey: model)
            if (error as? URLError)?.code != .cancelled {
                lastError = "\(model.title) 下载失败：\(error.localizedDescription)"
            }
            refreshDownloadedModels()
        }
    }

    func delete(_ model: OfflineModelID) {
        try? FileManager.default.removeItem(at: localURL(for: model))
        refreshDownloadedModels()
    }

    // MARK: - 下载（带真实进度、取消支持与 HTTP 状态检查）

    private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate {
        var onProgress: ((Double) -> Void)?
        var continuation: CheckedContinuation<URL, Error>?

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                        totalBytesExpectedToWrite: Int64) {
            guard totalBytesExpectedToWrite > 0 else { return }
            onProgress?(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {
            if let http = downloadTask.response as? HTTPURLResponse,
               !(200..<300).contains(http.statusCode) {
                try? FileManager.default.removeItem(at: location)
                continuation?.resume(throwing: NSError(
                    domain: "ModelDownload",
                    code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "服务器返回 HTTP \(http.statusCode)"]
                ))
                continuation = nil
                return
            }

            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("wensheng-model-\(UUID().uuidString).gz")
            do {
                try FileManager.default.moveItem(at: location, to: dest)
                continuation?.resume(returning: dest)
            } catch {
                continuation?.resume(throwing: error)
            }
            continuation = nil
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                continuation?.resume(throwing: error)
                continuation = nil
            }
        }
    }

    private nonisolated static func downloadToTempFile(
        from url: URL,
        onTaskCreated: @escaping (URLSessionDownloadTask) -> Void,
        onProgress: @escaping (Double) -> Void
    ) async throws -> URL {
        let delegate = DownloadDelegate()
        delegate.onProgress = onProgress
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            delegate.continuation = cont
            let task = session.downloadTask(with: url)
            onTaskCreated(task)
            task.resume()
        }
    }

    // MARK: - 流式 gzip 解压（恒定 ~128KB 内存占用）

    private nonisolated static func gunzipFile(from srcURL: URL, to dstURL: URL) throws -> Int64 {
        let srcHandle = try FileHandle(forReadingFrom: srcURL)
        defer { try? srcHandle.close() }

        let fileSize = try srcHandle.seekToEnd()
        guard fileSize > 18 else { throw gunzipError("文件过小，不是合法 gzip") }

        try srcHandle.seek(toOffset: 0)
        let headerReadLen = min(Int(fileSize), 65536)
        guard let headerData = try srcHandle.read(upToCount: headerReadLen) else {
            throw gunzipError("读取 gzip 头失败")
        }
        let headerBytes = [UInt8](headerData)
        guard headerBytes.count > 10, headerBytes[0] == 0x1f, headerBytes[1] == 0x8b, headerBytes[2] == 8 else {
            throw gunzipError("下载到的不是 gzip 文件（请检查网络代理或尝试切换镜像）")
        }

        let flags = headerBytes[3]
        var offset = 10
        if flags & 0x04 != 0 {
            guard offset + 2 <= headerBytes.count else { throw gunzipError("gzip FEXTRA 损坏") }
            let extraLen = Int(headerBytes[offset]) | (Int(headerBytes[offset + 1]) << 8)
            offset += 2 + extraLen
        }
        if flags & 0x08 != 0 {
            while offset < headerBytes.count, headerBytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flags & 0x10 != 0 {
            while offset < headerBytes.count, headerBytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flags & 0x02 != 0 { offset += 2 }

        let trailerStart = Int(fileSize) - 8
        guard offset < trailerStart else { throw gunzipError("gzip 文件头损坏") }

        try srcHandle.seek(toOffset: UInt64(trailerStart))
        guard let trailerData = try srcHandle.read(upToCount: 8), trailerData.count == 8 else {
            throw gunzipError("读取 gzip 校验尾失败")
        }
        let trailer = [UInt8](trailerData)
        let expectedISize = UInt32(trailer[4])
            | (UInt32(trailer[5]) << 8)
            | (UInt32(trailer[6]) << 16)
            | (UInt32(trailer[7]) << 24)

        FileManager.default.createFile(atPath: dstURL.path, contents: nil)
        let dstHandle = try FileHandle(forWritingTo: dstURL)
        defer { try? dstHandle.close() }

        try srcHandle.seek(toOffset: UInt64(offset))

        let chunkSize = 65536
        let srcBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        let dstBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer {
            srcBuf.deallocate()
            dstBuf.deallocate()
        }

        var stream = compression_stream(
            dst_ptr: dstBuf,
            dst_size: chunkSize,
            src_ptr: UnsafePointer(srcBuf),
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw gunzipError("初始化解压流失败")
        }
        defer { compression_stream_destroy(&stream) }

        stream.src_ptr = UnsafePointer(srcBuf)
        stream.src_size = 0

        var remaining = trailerStart - offset
        var totalWritten: Int64 = 0

        while true {
            if stream.src_size == 0 && remaining > 0 {
                let toRead = min(chunkSize, remaining)
                guard let chunk = try srcHandle.read(upToCount: toRead), !chunk.isEmpty else {
                    throw gunzipError("gzip 数据流提前结束")
                }
                chunk.copyBytes(to: srcBuf, count: chunk.count)
                stream.src_ptr = UnsafePointer(srcBuf)
                stream.src_size = chunk.count
                remaining -= chunk.count
            }

            stream.dst_ptr = dstBuf
            stream.dst_size = chunkSize
            let flagsValue: Int32 = (remaining == 0) ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
            let status = compression_stream_process(&stream, flagsValue)

            let produced = chunkSize - stream.dst_size
            if produced > 0 {
                try dstHandle.write(contentsOf: Data(bytes: dstBuf, count: produced))
                totalWritten += Int64(produced)
            }

            switch status {
            case COMPRESSION_STATUS_END:
                guard totalWritten > 0,
                      UInt32(truncatingIfNeeded: totalWritten) == expectedISize else {
                    throw gunzipError("gzip 解压大小校验不匹配（\(totalWritten) / \(expectedISize)）")
                }
                return totalWritten
            case COMPRESSION_STATUS_ERROR:
                throw gunzipError("gzip 流解码失败")
            default:
                if produced == 0 && stream.src_size == 0 && remaining == 0 {
                    throw gunzipError("gzip 流意外终止")
                }
            }
        }
    }

    private nonisolated static func gunzipError(_ reason: String) -> NSError {
        NSError(domain: "ModelDownload", code: -2, userInfo: [NSLocalizedDescriptionKey: reason])
    }
}
