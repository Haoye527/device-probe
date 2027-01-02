import Foundation

@MainActor
final class AIService: ObservableObject {
    @Published var profiles: [AIProfile] = [] {
        didSet { persistProfiles() }
    }
    @Published var selectedProfileID: UUID? {
        didSet {
            if let id = selectedProfileID {
                UserDefaults.standard.set(id.uuidString, forKey: Self.selectedIDKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.selectedIDKey)
            }
        }
    }

    private static let profilesKey = "ai_profiles_v2"
    private static let selectedIDKey = "ai_selected_profile_id"

    var selectedProfile: AIProfile? {
        if let id = selectedProfileID, let match = profiles.first(where: { $0.id == id }) {
            return match
        }
        return profiles.first
    }

    var firstConfiguredProfile: AIProfile? {
        profiles.first { !apiKey(for: $0.id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var hasAPIKeyForSelectedProfile: Bool {
        guard let active = selectedProfile else { return false }
        return !apiKey(for: active.id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var selectedProvider: AIProviderType {
        selectedProfile?.provider ?? .openai
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.profilesKey),
           let decoded = try? JSONDecoder().decode([AIProfile].self, from: data) {
            self.profiles = decoded
            if let savedID = UserDefaults.standard.string(forKey: Self.selectedIDKey),
               let uuid = UUID(uuidString: savedID),
               let savedProfile = decoded.first(where: { $0.id == uuid }) {
                let savedHasKey = !KeychainHelper.read(for: Self.keychainAccount(for: savedProfile.id))
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if !savedHasKey,
                   let configured = decoded.first(where: {
                       !KeychainHelper.read(for: Self.keychainAccount(for: $0.id))
                           .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                   }) {
                    self.selectedProfileID = configured.id
                } else {
                    self.selectedProfileID = uuid
                }
            } else {
                let configured = decoded.first {
                    !KeychainHelper.read(for: Self.keychainAccount(for: $0.id))
                        .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                self.selectedProfileID = configured?.id ?? decoded.first?.id
            }
        } else {
            migrateLegacyProfiles()
        }
    }

    private func migrateLegacyProfiles() {
        let legacyProviderRaw = UserDefaults.standard.string(forKey: "ai_provider") ?? AIProviderType.openai.rawValue
        let legacyProvider = AIProviderType(rawValue: legacyProviderRaw) ?? .openai
        let openaiModel = UserDefaults.standard.string(forKey: "openai_model") ?? AIProviderType.openai.defaultModel
        let geminiModel = UserDefaults.standard.string(forKey: "gemini_model") ?? AIProviderType.gemini.defaultModel
        let customBaseURL = UserDefaults.standard.string(forKey: "custom_base_url") ?? AIProviderType.custom.defaultBaseURL
        let customModel = UserDefaults.standard.string(forKey: "custom_model") ?? AIProviderType.custom.defaultModel

        let openaiProfile = AIProfile(name: "OpenAI", provider: .openai, baseURL: AIProviderType.openai.defaultBaseURL, model: openaiModel)
        let geminiProfile = AIProfile(name: "Gemini", provider: .gemini, baseURL: AIProviderType.gemini.defaultBaseURL, model: geminiModel)
        let customProfile = AIProfile(name: "DeepSeek / 兼容接口", provider: .custom, baseURL: customBaseURL, model: customModel)

        self.profiles = [openaiProfile, geminiProfile, customProfile]

        for (legacyKey, profile) in [
            (AIProviderType.openai.rawValue, openaiProfile),
            (AIProviderType.gemini.rawValue, geminiProfile),
            (AIProviderType.custom.rawValue, customProfile)
        ] {
            let oldSecret = KeychainHelper.read(for: legacyKey)
            if !oldSecret.isEmpty {
                setAPIKey(oldSecret, for: profile.id)
            }
        }

        switch legacyProvider {
        case .openai: self.selectedProfileID = openaiProfile.id
        case .gemini: self.selectedProfileID = geminiProfile.id
        case .custom: self.selectedProfileID = customProfile.id
        }
    }

    private func persistProfiles() {
        if let encoded = try? JSONEncoder().encode(profiles) {
            UserDefaults.standard.set(encoded, forKey: Self.profilesKey)
        }
    }

    private static func keychainAccount(for profileID: UUID) -> String {
        "profile_\(profileID.uuidString)"
    }

    func apiKey(for profileID: UUID) -> String {
        KeychainHelper.read(for: Self.keychainAccount(for: profileID))
    }

    func setAPIKey(_ key: String, for profileID: UUID) {
        KeychainHelper.save(key.trimmingCharacters(in: .whitespacesAndNewlines), for: Self.keychainAccount(for: profileID))
    }

    func selectProfile(_ profile: AIProfile) {
        selectedProfileID = profile.id
    }

    @discardableResult
    func addProfile(name: String, provider: AIProviderType, baseURL: String, model: String, apiKey: String) -> AIProfile {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = AIProfile(
            name: trimmedName.isEmpty ? provider.rawValue : trimmedName,
            provider: provider,
            baseURL: trimmedURL.isEmpty ? provider.defaultBaseURL : trimmedURL,
            model: trimmedModel.isEmpty ? provider.defaultModel : trimmedModel
        )
        profiles.append(profile)
        if !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            setAPIKey(apiKey, for: profile.id)
        }
        selectedProfileID = profile.id
        return profile
    }

    func updateProfile(_ updated: AIProfile) {
        guard let idx = profiles.firstIndex(where: { $0.id == updated.id }) else { return }
        profiles[idx] = updated
    }

    func deleteProfile(_ profile: AIProfile) {
        setAPIKey("", for: profile.id)
        profiles.removeAll { $0.id == profile.id }
        if selectedProfileID == profile.id {
            selectedProfileID = profiles.first?.id
        }
    }

    func analyze(transcript: String, template: AnalysisTemplate) async throws -> String {
        try await sendPrompt(system: template.systemPrompt, user: transcript)
    }

    func streamAnalyze(
        transcript: String,
        template: AnalysisTemplate,
        onDelta: @MainActor @escaping (String) -> Void
    ) async throws -> String {
        try await streamPrompt(system: template.systemPrompt, user: transcript, onDelta: onDelta)
    }

    func suggestTitle(for transcript: String) async throws -> String {
        let snippet = String(transcript.prefix(2000))
        let system = "请根据录音内容起一个简短准确的中文标题（不超过16个字），不要加引号、句号或多余解释，直接输出标题文本。"
        let raw = try await sendPrompt(system: system, user: snippet)
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "“”\"'。"))
    }

    /// 针对离线/云端 ASR 常见的中文同音错字与断句进行并发批处理上下文纠错（最多 5 路并发），严格保留原分段时间戳。
    @discardableResult
    func correctTranscriptSegments(
        _ segments: [TranscriptSegment],
        onProgress: (@MainActor (Double) -> Void)? = nil
    ) async throws -> Int {
        let sorted = segments.sorted { $0.startTime < $1.startTime }
        let valid = sorted.filter { seg in
            let t = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return !t.isEmpty
                && !t.hasPrefix("（未识别到语音）")
                && !t.hasPrefix("转写失败：")
                && !t.hasPrefix("（备用引擎）")
        }
        guard !valid.isEmpty else { return 0 }

        let system = """
        你是一个专业中文语音识别后纠错助手。用户会给你按行编号的离线语音转写结果，其中常有同音错别字、漏字或标点不准（例如把"小爱同学"误识别为"小孩同学"，把"晚安妈妈"误识别为"我安妈妈"）。
        请结合上下文仅修正同音错字、通顺度与标点，**必须严格保持每行开头的 `[序号]` 编号不变**，不要合并、拆分或删减任何行，也不要输出多余解释。
        """

        let batchSize = 60
        var batches: [[TranscriptSegment]] = []
        var payloads: [(index: Int, text: String)] = []
        var start = 0
        while start < valid.count {
            let end = min(start + batchSize, valid.count)
            let batch = Array(valid[start..<end])
            let input = batch.enumerated().map { idx, seg in "[\(idx)] \(seg.text)" }.joined(separator: "\n")
            payloads.append((batches.count, input))
            batches.append(batch)
            start = end
        }

        let maxConcurrency = min(5, payloads.count)
        var updatedCount = 0
        var completed = 0

        try await withThrowingTaskGroup(of: (Int, String?).self) { group in
            var nextIdx = 0
            for _ in 0..<maxConcurrency {
                let item = payloads[nextIdx]
                nextIdx += 1
                group.addTask { [weak self] in
                    guard let self else { return (item.index, nil) }
                    let out = try await self.sendPrompt(system: system, user: item.text)
                    return (item.index, out)
                }
            }

            while let (bIdx, output) = try await group.next() {
                try Task.checkCancellation()
                if let output {
                    let batch = batches[bIdx]
                    for rawLine in output.components(separatedBy: .newlines) {
                        let line = rawLine.trimmingCharacters(in: .whitespaces)
                        guard line.hasPrefix("["),
                              let closeIdx = line.firstIndex(of: "]"),
                              let idx = Int(line[line.index(after: line.startIndex)..<closeIdx]),
                              idx >= 0, idx < batch.count else {
                            continue
                        }
                        let corrected = String(line[line.index(after: closeIdx)...]).trimmingCharacters(in: .whitespaces)
                        if !corrected.isEmpty && batch[idx].text != corrected {
                            batch[idx].text = corrected
                            updatedCount += 1
                        }
                    }
                }
                completed += 1
                onProgress?(Double(completed) / Double(payloads.count))

                if nextIdx < payloads.count {
                    let item = payloads[nextIdx]
                    nextIdx += 1
                    group.addTask { [weak self] in
                        guard let self else { return (item.index, nil) }
                        let out = try await self.sendPrompt(system: system, user: item.text)
                        return (item.index, out)
                    }
                }
            }
        }
        return updatedCount
    }

    func streamAskQuestion(
        _ question: String,
        history: [(role: String, content: String)],
        context: String,
        onDelta: @MainActor @escaping (String) -> Void
    ) async throws -> String {
        let system = """
        你是用户的个人记忆库助手「闻声 AI」，输出面向阅读与归档的高质量 Markdown 文档。
        请遵循以下排版规范：
        1. 开头用引用块给出 1-2 句高浓度核心结论（`> 核心结论：...`）；
        2. 正文用 `##` 分小节，善用要点列表（`-`）、有序步骤（`1.`）、任务清单（`- [ ]`）或 Markdown 表格（`| 维度 | 要点 |`）呈现结构化信息，避免大段无分段文字；
        3. 若引用录音中的关键事实或时间点，仅在相关小节或结论末尾附上 1 次 `【录音标题 mm:ss】` 引用，严禁每行重复标注 `00:00`。
        """
        var historyText = ""
        if !history.isEmpty {
            let recent = history.suffix(6).map { "\($0.role == "user" ? "用户" : "助手")：\($0.content)" }.joined(separator: "\n")
            historyText = "\n\n【此前对话】\n\(recent)"
        }
        let userPrompt = "【历史记录】\n\(context)\(historyText)\n\n【当前问题】\n\(question)"
        return try await streamPrompt(system: system, user: userPrompt, onDelta: onDelta)
    }

    func generateDailyReview(
        dayLabel: String,
        recordingsText: String,
        notesText: String
    ) async throws -> (overview: String, categories: [DailyReviewCategoryCard]) {
        let system = """
        你是用户的个人记忆回顾编辑。请基于用户提供的「当日语音记录」与「当日手记」，提炼当天回顾，必须严格输出一个合法 JSON 对象（不要使用 ```json 代码块包裹，也不要附加任何前后解释）：
        {
          "overview": "用 2-4 句自然流畅的第一人称/客观回顾串起今天做了什么、关键进展与感受，简洁有温度。",
          "categories": [
            {
              "title": "工作信息总结",
              "items": ["精炼的一句话要点1", "精炼的一句话要点2"]
            }
          ]
        }
        规则：
        - categories 按实际内容分类（如「工作信息总结」「学习笔记总结」「生活与灵感」「待办与提醒」），只保留有内容的分类（1-4 组，每组 1-5 条）；
        - 每条 item 不超过 35 个字，直奔重点，不加序号前缀。
        """
        var sections: [String] = ["日期：\(dayLabel)"]
        if !recordingsText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append("【当日录音摘要与原话】\n\(recordingsText)")
        }
        if !notesText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append("【当日手记】\n\(notesText)")
        }
        let raw = try await sendPrompt(system: system, user: sections.joined(separator: "\n\n"))
        return Self.parseDailyReviewJSON(raw)
    }

    private static func parseDailyReviewJSON(_ raw: String) -> (overview: String, categories: [DailyReviewCategoryCard]) {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("```") {
            let lines = cleaned.components(separatedBy: .newlines)
            let filtered = lines.filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }
            cleaned = filtered.joined(separator: "\n")
        }
        if let start = cleaned.firstIndex(of: "{"), let end = cleaned.lastIndex(of: "}") {
            let jsonSlice = String(cleaned[start...end])
            if let data = jsonSlice.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let overview = (obj["overview"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                var cards: [DailyReviewCategoryCard] = []
                if let rawCats = obj["categories"] as? [[String: Any]] {
                    for cat in rawCats {
                        let title = (cat["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let items = (cat["items"] as? [String])?
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty } ?? []
                        if !title.isEmpty && !items.isEmpty {
                            cards.append(DailyReviewCategoryCard(title: title, items: items))
                        }
                    }
                }
                if !overview.isEmpty || !cards.isEmpty {
                    return (overview.isEmpty ? "当日记录已整理完成。" : overview, cards)
                }
            }
        }
        return (cleaned, [])
    }

    func testProfile(_ profile: AIProfile) async throws {
        _ = try await sendPrompt(system: "Reply OK", user: "Ping", using: profile)
    }

    func sendPrompt(system: String, user: String, using explicitProfile: AIProfile? = nil) async throws -> String {
        let (profile, key) = try activeCredentials(for: explicitProfile)
        switch profile.provider {
        case .openai:
            return try await callOpenAICompatible(
                baseURL: profile.baseURL.isEmpty ? AIProviderType.openai.defaultBaseURL : profile.baseURL,
                apiKey: key,
                model: profile.model,
                system: system,
                user: user
            )
        case .custom:
            return try await callOpenAICompatible(
                baseURL: profile.baseURL,
                apiKey: key,
                model: profile.model,
                system: system,
                user: user
            )
        case .gemini:
            return try await callGeminiNative(apiKey: key, model: profile.model, system: system, user: user)
        }
    }

    func streamPrompt(
        system: String,
        user: String,
        using explicitProfile: AIProfile? = nil,
        onDelta: @MainActor @escaping (String) -> Void
    ) async throws -> String {
        let (profile, key) = try activeCredentials(for: explicitProfile)
        switch profile.provider {
        case .openai:
            return try await streamOpenAICompatible(
                baseURL: profile.baseURL.isEmpty ? AIProviderType.openai.defaultBaseURL : profile.baseURL,
                apiKey: key,
                model: profile.model,
                system: system,
                user: user,
                onDelta: onDelta
            )
        case .custom:
            return try await streamOpenAICompatible(
                baseURL: profile.baseURL,
                apiKey: key,
                model: profile.model,
                system: system,
                user: user,
                onDelta: onDelta
            )
        case .gemini:
            return try await streamGeminiNative(apiKey: key, model: profile.model, system: system, user: user, onDelta: onDelta)
        }
    }

    private func activeCredentials(for explicitProfile: AIProfile? = nil) throws -> (AIProfile, String) {
        guard let profile = explicitProfile ?? selectedProfile else {
            throw NSError(domain: "AIService", code: 400, userInfo: [NSLocalizedDescriptionKey: "请先在设置中添加并选择一个 AI 接口"])
        }
        let key = apiKey(for: profile.id).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw NSError(domain: "AIService", code: 401, userInfo: [NSLocalizedDescriptionKey: "请先为「\(profile.name)」配置 API Key"])
        }
        return (profile, key)
    }

    private func buildOpenAIRequest(baseURL: String, apiKey: String, model: String, system: String, user: String, stream: Bool) throws -> URLRequest {
        let url = try Self.chatCompletionsURL(from: baseURL)
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw NSError(domain: "AIService", code: 401, userInfo: [NSLocalizedDescriptionKey: "API Key 为空，请在设置里填好 Key 再测试"])
        }
        guard !trimmedModel.isEmpty else {
            throw NSError(domain: "AIService", code: 400, userInfo: [NSLocalizedDescriptionKey: "模型名称为空，请填模型名（如 deepseek-chat）"])
        }
        var req = URLRequest(url: url, timeoutInterval: 90)
        req.httpMethod = "POST"
        req.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(stream ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")

        let payload: [String: Any] = [
            "model": trimmedModel,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user]
            ],
            "stream": stream
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return req
    }

    private func callOpenAICompatible(baseURL: String, apiKey: String, model: String, system: String, user: String) async throws -> String {
        let req = try buildOpenAIRequest(baseURL: baseURL, apiKey: apiKey, model: model, system: system, user: user, stream: false)
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]

        if let choices = json?["choices"] as? [[String: Any]],
           let msg = choices.first?["message"] as? [String: Any] {
            if let content = msg["content"] as? String, !content.isEmpty {
                return content
            }
            if let parts = msg["content"] as? [[String: Any]] {
                let text = parts.compactMap { $0["text"] as? String }.joined()
                if !text.isEmpty { return text }
            }
            if let reasoning = msg["reasoning_content"] as? String, !reasoning.isEmpty {
                return reasoning
            }
        }
        throw Self.httpError(status: status, data: data, json: json)
    }

    private func streamOpenAICompatible(
        baseURL: String,
        apiKey: String,
        model: String,
        system: String,
        user: String,
        onDelta: @MainActor @escaping (String) -> Void
    ) async throws -> String {
        let req = try buildOpenAIRequest(baseURL: baseURL, apiKey: apiKey, model: model, system: system, user: user, stream: true)
        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        if !(200..<300).contains(status) {
            var errorData = Data()
            for try await byte in bytes {
                errorData.append(byte)
                if errorData.count >= 4096 { break }
            }
            let json = try? JSONSerialization.jsonObject(with: errorData) as? [String: Any]
            throw Self.httpError(status: status, data: errorData, json: json)
        }

        var fullText = ""
        var rawFallback = ""

        for try await line in bytes.lines {
            try Task.checkCancellation()
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            if trimmed.hasPrefix("data:") {
                let payloadStr = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payloadStr == "[DONE]" { break }
                guard let data = payloadStr.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let choices = json["choices"] as? [[String: Any]],
                      let first = choices.first else {
                    continue
                }
                if let delta = first["delta"] as? [String: Any] {
                    let piece = (delta["content"] as? String) ?? (delta["reasoning_content"] as? String) ?? ""
                    if !piece.isEmpty {
                        fullText += piece
                        onDelta(piece)
                    }
                } else if let msg = first["message"] as? [String: Any],
                          let content = msg["content"] as? String, !content.isEmpty {
                    fullText += content
                    onDelta(content)
                }
            } else {
                rawFallback += trimmed
            }
        }

        if fullText.isEmpty, let data = rawFallback.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let choices = json["choices"] as? [[String: Any]],
               let msg = choices.first?["message"] as? [String: Any],
               let content = msg["content"] as? String, !content.isEmpty {
                onDelta(content)
                return content
            }
            throw Self.httpError(status: status, data: data, json: json)
        }
        return fullText
    }

    static func chatCompletionsURL(from baseURL: String) throws -> URL {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard !base.isEmpty else {
            throw NSError(domain: "AIService", code: 400, userInfo: [NSLocalizedDescriptionKey: "Base URL 为空，请填接口地址（如 https://api.deepseek.com/v1）"])
        }
        if !base.lowercased().hasPrefix("http://"), !base.lowercased().hasPrefix("https://") {
            base = "https://" + base
        }
        let full = base.lowercased().hasSuffix("/chat/completions") ? base : base + "/chat/completions"
        guard let url = URL(string: full), url.host != nil else {
            throw NSError(domain: "AIService", code: 400, userInfo: [NSLocalizedDescriptionKey: "Base URL 格式不对：\(baseURL)"])
        }
        return url
    }

    static func httpError(status: Int, data: Data, json: [String: Any]?) -> NSError {
        var detail = ""
        if let err = json?["error"] as? [String: Any], let msg = err["message"] as? String {
            detail = msg
        } else if let msg = json?["message"] as? String {
            detail = msg
        } else {
            detail = String(data: data.prefix(300), encoding: .utf8) ?? ""
        }
        let hint: String
        switch status {
        case 401, 403: hint = "（多半是 API Key 不对或没填）"
        case 404: hint = "（多半是 Base URL 或模型名不对）"
        case 402: hint = "（多半是账户余额不足）"
        case 429: hint = "（请求太频繁或额度受限）"
        default: hint = ""
        }
        let text = status > 0
            ? "接口返回 HTTP \(status)\(hint)：\(detail.isEmpty ? "无返回内容" : detail)"
            : "接口返回无法解析：\(detail.isEmpty ? "无返回内容" : detail)"
        return NSError(domain: "AIService", code: status, userInfo: [NSLocalizedDescriptionKey: text])
    }

    private func buildGeminiRequest(apiKey: String, model: String, system: String, user: String, stream: Bool) throws -> URLRequest {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw NSError(domain: "AIService", code: 401, userInfo: [NSLocalizedDescriptionKey: "Gemini API Key 为空"])
        }
        guard !trimmedModel.isEmpty,
              let encodedModel = trimmedModel.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            throw NSError(domain: "AIService", code: 400, userInfo: [NSLocalizedDescriptionKey: "Gemini 模型名称格式有误"])
        }
        let endpoint = stream ? "streamGenerateContent?alt=sse" : "generateContent"
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(encodedModel):\(endpoint)") else {
            throw NSError(domain: "AIService", code: 400, userInfo: [NSLocalizedDescriptionKey: "Gemini 请求地址无效"])
        }

        var req = URLRequest(url: url, timeoutInterval: 90)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(trimmedKey, forHTTPHeaderField: "x-goog-api-key")

        let payload: [String: Any] = [
            "system_instruction": ["parts": [["text": system]]],
            "contents": [["parts": [["text": user]]]]
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return req
    }

    private func callGeminiNative(apiKey: String, model: String, system: String, user: String) async throws -> String {
        let req = try buildGeminiRequest(apiKey: apiKey, model: model, system: system, user: user, stream: false)
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]

        if let candidates = json?["candidates"] as? [[String: Any]] {
            if let content = candidates.first?["content"] as? [String: Any],
               let parts = content["parts"] as? [[String: Any]] {
                let text = parts.compactMap { $0["text"] as? String }.joined()
                if !text.isEmpty { return text }
            }
            if let finishReason = candidates.first?["finishReason"] as? String, finishReason != "STOP" {
                throw NSError(domain: "AIService", code: status, userInfo: [NSLocalizedDescriptionKey: "Gemini 未返回内容（原因：\(finishReason)）"])
            }
        }
        throw Self.httpError(status: status, data: data, json: json)
    }

    private func streamGeminiNative(
        apiKey: String,
        model: String,
        system: String,
        user: String,
        onDelta: @MainActor @escaping (String) -> Void
    ) async throws -> String {
        let req = try buildGeminiRequest(apiKey: apiKey, model: model, system: system, user: user, stream: true)
        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        if !(200..<300).contains(status) {
            var errorData = Data()
            for try await byte in bytes {
                errorData.append(byte)
                if errorData.count >= 4096 { break }
            }
            let json = try? JSONSerialization.jsonObject(with: errorData) as? [String: Any]
            throw Self.httpError(status: status, data: errorData, json: json)
        }

        var fullText = ""
        for try await line in bytes.lines {
            try Task.checkCancellation()
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("data:") else { continue }
            let payloadStr = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let data = payloadStr.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let candidates = json["candidates"] as? [[String: Any]],
                  let content = candidates.first?["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]] else {
                continue
            }
            let chunk = parts.compactMap { $0["text"] as? String }.joined()
            if !chunk.isEmpty {
                fullText += chunk
                onDelta(chunk)
            }
        }
        return fullText
    }
}
