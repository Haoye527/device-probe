import Foundation
import AVFoundation

/// 阿里云百炼（DashScope）千问语音识别引擎：
/// - `qwen-audio-3.1-asr-flash`：多模态同步接口（WAV Base64 分片提交，低延迟）
/// - `qwen-audio-3.1-asr-flash-filetrans`：长音频异步转写接口（临时 OSS 上传 + 异步任务轮询 + 毫秒级句段时间戳）
final class QwenASREngine: @unchecked Sendable {
    static let shared = QwenASREngine()
    private init() {}

    static let defaultBaseURL = "https://dashscope.aliyuncs.com/api/v1"
    static let defaultFlashModel = "qwen-audio-3.1-asr-flash"
    static let defaultFiletransModel = "qwen-audio-3.1-asr-flash-filetrans"
    private static let apiKeyAccount = "qwen_dashscope_asr_apikey"

    static func readAPIKey() -> String {
        KeychainHelper.read(for: apiKeyAccount)
    }

    static func saveAPIKey(_ key: String) {
        KeychainHelper.save(key.trimmingCharacters(in: .whitespacesAndNewlines), for: apiKeyAccount)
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

    func transcribe(
        audioURL: URL,
        languageCode: String,
        useFiletrans: Bool,
        baseURL: String,
        apiKey: String,
        model: String,
        enableITN: Bool = true,
        enableDiarization: Bool = true,
        onTaskIDCreated: (@MainActor (String) -> Void)? = nil
    ) async throws -> (segments: [TranscriptSegment], detectedLanguage: String?) {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw NSError(domain: "QwenASR", code: 401,
                          userInfo: [NSLocalizedDescriptionKey: "请先在设置中配置千问 ASR（DashScope）API Key"])
        }
        let apiBase = try Self.normalizedAPIV1Base(baseURL)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModel = trimmedModel.isEmpty ? (useFiletrans ? Self.defaultFiletransModel : Self.defaultFlashModel) : trimmedModel

        if useFiletrans {
            return try await transcribeFiletrans(
                audioURL: audioURL,
                languageCode: languageCode,
                apiBase: apiBase,
                apiKey: trimmedKey,
                model: effectiveModel,
                enableITN: enableITN,
                enableDiarization: enableDiarization,
                onTaskIDCreated: onTaskIDCreated
            )
        } else {
            return try await transcribeFlash(
                audioURL: audioURL,
                languageCode: languageCode,
                apiBase: apiBase,
                apiKey: trimmedKey,
                model: effectiveModel,
                enableITN: enableITN
            )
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

    // MARK: - 模式 1：qwen-audio-3.1-asr-flash（90 秒 WAV 分片并发同步转写，提速 5x+）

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

    private func transcribeFlash(
        audioURL: URL,
        languageCode: String,
        apiBase: URL,
        apiKey: String,
        model: String,
        enableITN: Bool
    ) async throws -> (segments: [TranscriptSegment], detectedLanguage: String?) {
        guard let reader = TinyASRBridge.PCMWindowReader(url: audioURL) else {
            throw NSError(domain: "QwenASR", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "音频解码为空，无法转写"])
        }

        let chunkSamples = 90 * 16000 // 每片 90 秒（~2.88MB WAV），并发窗口上限 5 路
        let maxConcurrency = 5
        var chunkResults: [FlashChunkResult] = []
        var pendingBatch: [FlashChunkJob] = []
        var chunkIndex = 0
        var totalSamples = 0

        func flushBatch(_ jobs: [FlashChunkJob]) async throws {
            guard !jobs.isEmpty else { return }
            let engine = self
            let waveResults = try await withThrowingTaskGroup(of: FlashChunkResult.self) { group in
                for job in jobs {
                    group.addTask {
                        let res = try await engine.callMultimodalASR(
                            wavData: job.wavData,
                            languageCode: languageCode,
                            apiBase: apiBase,
                            apiKey: apiKey,
                            model: model,
                            enableITN: enableITN
                        )
                        return FlashChunkResult(
                            index: job.index,
                            startTime: job.startTime,
                            endTime: job.endTime,
                            text: res.text,
                            detectedLanguage: res.detectedLanguage
                        )
                    }
                }
                var collected: [FlashChunkResult] = []
                collected.reserveCapacity(jobs.count)
                for try await item in group {
                    collected.append(item)
                }
                return collected
            }
            chunkResults.append(contentsOf: waveResults)
        }

        while let rawSlice = await Task.detached(priority: .userInitiated, operation: {
            reader.nextWindow(maxSamples: chunkSamples)
        }).value {
            var slice = rawSlice
            let startTime = Double(totalSamples) / 16000.0
            totalSamples += slice.count
            let endTime = Double(totalSamples) / 16000.0
            TinyASRBridge.enhanceSpeechPCM(&slice, maxGain: 4.5)

            if Self.rms(slice) >= 0.002 {
                let wav = Self.encodeWAV16kMono(samples: slice)
                pendingBatch.append(FlashChunkJob(index: chunkIndex, startTime: startTime, endTime: endTime, wavData: wav))
                chunkIndex += 1
                if pendingBatch.count >= maxConcurrency {
                    let batch = pendingBatch
                    pendingBatch.removeAll(keepingCapacity: true)
                    try await flushBatch(batch)
                }
            }
        }
        try await flushBatch(pendingBatch)

        guard totalSamples > 0 else {
            throw NSError(domain: "QwenASR", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "音频解码为空，无法转写"])
        }
        let totalDuration = Double(totalSamples) / 16000.0

        var segments: [TranscriptSegment] = []
        var detectedLang: String?
        for item in chunkResults.sorted(by: { $0.index < $1.index }) {
            if detectedLang == nil { detectedLang = item.detectedLanguage }
            if !item.text.isEmpty {
                segments.append(contentsOf: Self.splitTextIntoTimedSegments(item.text, start: item.startTime, end: item.endTime))
            }
        }

        if segments.isEmpty {
            return ([TranscriptSegment(startTime: 0, endTime: totalDuration, text: "（未识别到语音）")], detectedLang)
        }
        return (segments, detectedLang)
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

        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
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
                throw Self.dashScopeError(status: status, data: data, json: json)
            }
            return (extracted.trimmingCharacters(in: .whitespacesAndNewlines), detected)
        }
        throw Self.dashScopeError(status: status, data: data, json: json)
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

        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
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

        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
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

            let (data, response) = try await URLSession.shared.data(for: req)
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

    private static func dashScopeError(status: Int, data: Data, json: [String: Any]?) -> NSError {
        let code = (json?["code"] as? String) ?? ""
        let message = (json?["message"] as? String)
            ?? (String(data: data.prefix(300), encoding: .utf8) ?? "无返回内容")
        let prefix = status > 0 ? "DashScope HTTP \(status)" : "DashScope 请求异常"
        let codePart = code.isEmpty ? "" : " [\(code)]"
        return NSError(domain: "QwenASR", code: status,
                       userInfo: [NSLocalizedDescriptionKey: "\(prefix)\(codePart)：\(message)"])
    }
}
