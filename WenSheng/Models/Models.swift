import Foundation
import SwiftData

enum ASREngineType: String, CaseIterable, Codable, Identifiable {
    case tinyASR = "TinyASR 离线引擎"
    case appleSpeech = "苹果系统引擎"
    case qwenASR = "千问云端 ASR（按时长优选）"

    var id: String { rawValue }

    var shortTitle: String {
        switch self {
        case .tinyASR: return "端侧离线"
        case .appleSpeech: return "苹果系统"
        case .qwenASR: return "千问云端"
        }
    }

    static func fromStored(_ raw: String) -> ASREngineType {
        if let exact = ASREngineType(rawValue: raw) { return exact }
        if raw.contains("千问") || raw.lowercased().contains("qwen") {
            return .qwenASR
        }
        if raw.contains("苹果") {
            return .appleSpeech
        }
        return .tinyASR
    }
}

enum AIProviderType: String, CaseIterable, Codable, Identifiable {
    case openai = "OpenAI"
    case gemini = "Gemini 原生"
    case custom = "第三方兼容"

    var id: String { rawValue }

    var defaultBaseURL: String {
        switch self {
        case .openai: return "https://api.openai.com/v1"
        case .gemini: return "https://generativelanguage.googleapis.com"
        case .custom: return "https://api.deepseek.com/v1"
        }
    }

    var defaultModel: String {
        switch self {
        case .openai: return "gpt-4o-mini"
        case .gemini: return "gemini-2.5-flash"
        case .custom: return "deepseek-chat"
        }
    }
}

struct AIProfile: Identifiable, Codable, Hashable {
    var id: UUID
    var name: String
    var provider: AIProviderType
    var baseURL: String
    var model: String

    init(
        id: UUID = UUID(),
        name: String,
        provider: AIProviderType,
        baseURL: String? = nil,
        model: String? = nil
    ) {
        self.id = id
        self.name = name
        self.provider = provider
        self.baseURL = baseURL ?? provider.defaultBaseURL
        self.model = model ?? provider.defaultModel
    }
}

struct QwenAPIEndpoint: Identifiable, Codable, Hashable {
    var id: UUID
    var name: String
    var baseURL: String
    var isEnabled: Bool

    init(
        id: UUID = UUID(),
        name: String = "备用千问 Key",
        baseURL: String = "https://dashscope.aliyuncs.com/api/v1",
        isEnabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.isEnabled = isEnabled
    }
}

enum AnalysisTemplate: String, CaseIterable, Codable, Identifiable {
    case meeting = "会议纪要"
    case interview = "访谈整理"
    case todo = "待办清单"

    var id: String { rawValue }

    var systemPrompt: String {
        switch self {
        case .meeting:
            return "你是一个专业的中文会议记录助手。请根据提供的录音转写文本，提炼出：1) 核心结论（3-5条）；2) 关键讨论点；3) 后续行动项（含负责人与时间）。使用清晰的 Markdown 格式输出。"
        case .interview:
            return "你是一个深度访谈整理助手。请根据录音文本，提炼受访者的核心观点、金句摘录以及主题脉络，使用清晰的 Markdown 格式输出。"
        case .todo:
            return "请从以下录音文本中提取所有明确的承诺、待办事项和下一步计划，每行以 '- [ ] ' 开头列出。"
        }
    }

    /// 从 AI 输出的待办 Markdown 中提取干净的待办标题列表。
    static func extractTodoTitles(from markdown: String) -> [String] {
        var titles: [String] = []
        for rawLine in markdown.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            var candidate: String?
            for prefix in ["- [ ] ", "- [x] ", "- [X] ", "* [ ] ", "* [x] ", "* [X] ", "- ", "* "] {
                if trimmed.hasPrefix(prefix) {
                    candidate = String(trimmed.dropFirst(prefix.count))
                    break
                }
            }
            if candidate == nil,
               let dotRange = trimmed.range(of: #"^\d+\.\s+"#, options: .regularExpression) {
                candidate = String(trimmed[dotRange.upperBound...])
            }
            if let clean = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
               !clean.isEmpty {
                titles.append(clean)
            }
        }
        return titles
    }
}

/// 一个可下载的离线模型：38 个 TinyASR 语言包 + VAD + TinyLID。
/// 文件名/大小/语言代码按官方 models.json 与 models/ 目录核实（2027-01-01）。
struct OfflineModelID: Hashable, Identifiable {
    struct Language: Hashable, Identifiable {
        let code: String
        let name: String
        var id: String { code }
    }

    let rawValue: String
    let title: String
    let sizeMB: Double
    let languages: [Language]

    var id: String { rawValue }
    var isLanguagePack: Bool { !languages.isEmpty }
    var isAvailable: Bool { true }

    /// 解压后在 TinyASRModels 目录里的文件名，桥接层按这个名字加载。
    var localFileName: String {
        switch rawValue {
        case "silero-vad": return "silero_vad.onnx"
        case "tinylid": return "tinylid.bin"
        default: return "\(rawValue).tzf"
        }
    }

    /// 官方模型地址（Hugging Face TelegramMessenger/TinyASR models/，支持切换国内镜像）。
    func downloadURL(useMirror: Bool = false) -> URL? {
        let file: String
        switch rawValue {
        case "silero-vad": file = "silero_vad.onnx.gz"
        case "tinylid": file = "tinylid.bin.gz"
        default: file = "\(rawValue).tzf.gz"
        }
        let host = useMirror ? "https://hf-mirror.com" : "https://huggingface.co"
        return URL(string: "\(host)/TelegramMessenger/TinyASR/resolve/main/models/\(file)")
    }

    var downloadURL: URL? { downloadURL(useMirror: false) }

    static let vad = OfflineModelID(rawValue: "silero-vad", title: "Silero-VAD 人声检测", sizeMB: 1.9, languages: [])
    static let lid = OfflineModelID(rawValue: "tinylid", title: "TinyLID 自动语种识别", sizeMB: 3.7, languages: [])

    /// 全部 38 个语言包，常用排前面，其余按官方清单。
    static let languagePacks: [OfflineModelID] = [
        OfflineModelID(rawValue: "zh", title: "中文", sizeMB: 35.5, languages: [Language(code: "zh-Hans", name: "简体中文"), Language(code: "zh-Hant", name: "繁体中文")]),
        OfflineModelID(rawValue: "en-ru-uk", title: "英语 / 俄语 / 乌克兰语", sizeMB: 31.9, languages: [Language(code: "en", name: "英语"), Language(code: "ru", name: "俄语"), Language(code: "uk", name: "乌克兰语")]),
        OfflineModelID(rawValue: "yue", title: "粤语", sizeMB: 37.9, languages: [Language(code: "yue", name: "粤语")]),
        OfflineModelID(rawValue: "ja", title: "日语", sizeMB: 37.0, languages: [Language(code: "ja", name: "日语"), Language(code: "ja-Hira", name: "日语（平假名）"), Language(code: "ja-Kana", name: "日语（片假名）")]),
        OfflineModelID(rawValue: "ko", title: "韩语", sizeMB: 36.0, languages: [Language(code: "ko", name: "韩语")]),
        OfflineModelID(rawValue: "fr-de", title: "法语 / 德语", sizeMB: 30.8, languages: [Language(code: "fr", name: "法语"), Language(code: "de", name: "德语")]),
        OfflineModelID(rawValue: "en-es-it-pt", title: "西班牙语 / 意大利语 / 葡萄牙语", sizeMB: 30.7, languages: [Language(code: "es", name: "西班牙语"), Language(code: "it", name: "意大利语"), Language(code: "pt", name: "葡萄牙语")]),
        OfflineModelID(rawValue: "ar", title: "阿拉伯语", sizeMB: 29.8, languages: [Language(code: "ar", name: "阿拉伯语"), Language(code: "ar-EG", name: "阿拉伯语（埃及）"), Language(code: "ar-Levantine", name: "阿拉伯语（黎凡特）"), Language(code: "ar-Gulf", name: "阿拉伯语（海湾）"), Language(code: "ar-IQ", name: "阿拉伯语（伊拉克）"), Language(code: "ar-MA", name: "阿拉伯语（摩洛哥）"), Language(code: "ar-DZ", name: "阿拉伯语（阿尔及利亚）"), Language(code: "ar-TN", name: "阿拉伯语（突尼斯）"), Language(code: "ar-LY", name: "阿拉伯语（利比亚）"), Language(code: "ar-SD", name: "阿拉伯语（苏丹）"), Language(code: "ar-YE", name: "阿拉伯语（也门）"), Language(code: "ar-MR", name: "阿拉伯语（毛里塔尼亚）")]),
        OfflineModelID(rawValue: "hi-mr-ur", title: "印地语 / 马拉地语 / 乌尔都语", sizeMB: 30.4, languages: [Language(code: "hi", name: "印地语"), Language(code: "mr", name: "马拉地语"), Language(code: "ur", name: "乌尔都语")]),
        OfflineModelID(rawValue: "id-ms", title: "印度尼西亚语 / 马来语", sizeMB: 29.9, languages: [Language(code: "id", name: "印度尼西亚语"), Language(code: "ms", name: "马来语")]),
        OfflineModelID(rawValue: "vi", title: "越南语", sizeMB: 35.1, languages: [Language(code: "vi", name: "越南语")]),
        OfflineModelID(rawValue: "th-lo", title: "泰语 / 老挝语", sizeMB: 35.1, languages: [Language(code: "th", name: "泰语"), Language(code: "lo", name: "老挝语")]),
        OfflineModelID(rawValue: "am", title: "阿姆哈拉语", sizeMB: 35.0, languages: [Language(code: "am", name: "阿姆哈拉语")]),
        OfflineModelID(rawValue: "be", title: "白俄罗斯语", sizeMB: 35.1, languages: [Language(code: "be", name: "白俄罗斯语")]),
        OfflineModelID(rawValue: "bg-sr-hr-bs-sl-mk", title: "保加利亚语 / 塞尔维亚语等", sizeMB: 35.1, languages: [Language(code: "bg", name: "保加利亚语"), Language(code: "sr", name: "塞尔维亚语"), Language(code: "sr-Latn", name: "塞尔维亚语（拉丁）"), Language(code: "hr", name: "克罗地亚语"), Language(code: "bs", name: "波斯尼亚语"), Language(code: "sl", name: "斯洛文尼亚语"), Language(code: "mk", name: "马其顿语")]),
        OfflineModelID(rawValue: "bn", title: "孟加拉语", sizeMB: 34.2, languages: [Language(code: "bn", name: "孟加拉语")]),
        OfflineModelID(rawValue: "el", title: "希腊语", sizeMB: 34.2, languages: [Language(code: "el", name: "希腊语")]),
        OfflineModelID(rawValue: "en-fa", title: "波斯语（轻量包）", sizeMB: 28.7, languages: [Language(code: "fa", name: "波斯语")]),
        OfflineModelID(rawValue: "en-km", title: "高棉语", sizeMB: 28.7, languages: [Language(code: "km", name: "高棉语")]),
        OfflineModelID(rawValue: "fa", title: "波斯语", sizeMB: 34.2, languages: [Language(code: "fa", name: "波斯语")]),
        OfflineModelID(rawValue: "gu-bn-pa-si-or-as", title: "古吉拉特语 / 旁遮普语等", sizeMB: 36.5, languages: [Language(code: "gu", name: "古吉拉特语"), Language(code: "pa", name: "旁遮普语"), Language(code: "si", name: "僧伽罗语"), Language(code: "or", name: "奥里亚语"), Language(code: "as", name: "阿萨姆语")]),
        OfflineModelID(rawValue: "he", title: "希伯来语", sizeMB: 36.1, languages: [Language(code: "he", name: "希伯来语")]),
        OfflineModelID(rawValue: "hu-fi-et", title: "匈牙利语 / 芬兰语 / 爱沙尼亚语", sizeMB: 36.0, languages: [Language(code: "hu", name: "匈牙利语"), Language(code: "fi", name: "芬兰语"), Language(code: "et", name: "爱沙尼亚语")]),
        OfflineModelID(rawValue: "ka-hy", title: "格鲁吉亚语 / 亚美尼亚语", sizeMB: 35.1, languages: [Language(code: "ka", name: "格鲁吉亚语"), Language(code: "hy", name: "亚美尼亚语")]),
        OfflineModelID(rawValue: "kk-ky", title: "哈萨克语 / 吉尔吉斯语", sizeMB: 36.0, languages: [Language(code: "kk", name: "哈萨克语"), Language(code: "ky", name: "吉尔吉斯语")]),
        OfflineModelID(rawValue: "ku", title: "库尔德语", sizeMB: 35.1, languages: [Language(code: "ku-Kurmanji", name: "库尔德语（库尔曼吉）"), Language(code: "ku-Sorani", name: "库尔德语（索拉尼）")]),
        OfflineModelID(rawValue: "lt-lv", title: "立陶宛语 / 拉脱维亚语", sizeMB: 35.1, languages: [Language(code: "lt", name: "立陶宛语"), Language(code: "lv", name: "拉脱维亚语")]),
        OfflineModelID(rawValue: "mn", title: "蒙古语", sizeMB: 35.0, languages: [Language(code: "mn", name: "蒙古语")]),
        OfflineModelID(rawValue: "my", title: "缅甸语", sizeMB: 34.2, languages: [Language(code: "my", name: "缅甸语")]),
        OfflineModelID(rawValue: "nl-sv-no-da-is-af", title: "荷兰语 / 瑞典语 / 挪威语等", sizeMB: 36.5, languages: [Language(code: "nl", name: "荷兰语"), Language(code: "sv", name: "瑞典语"), Language(code: "no-Bokmål", name: "挪威语（书面）"), Language(code: "no-Nynorsk", name: "挪威语（新挪威）"), Language(code: "da", name: "丹麦语"), Language(code: "is", name: "冰岛语"), Language(code: "af", name: "南非荷兰语")]),
        OfflineModelID(rawValue: "pl-cs-sk", title: "波兰语 / 捷克语 / 斯洛伐克语", sizeMB: 30.3, languages: [Language(code: "pl", name: "波兰语"), Language(code: "cs", name: "捷克语"), Language(code: "sk", name: "斯洛伐克语")]),
        OfflineModelID(rawValue: "ro-sq", title: "罗马尼亚语 / 阿尔巴尼亚语", sizeMB: 35.1, languages: [Language(code: "ro", name: "罗马尼亚语"), Language(code: "sq", name: "阿尔巴尼亚语")]),
        OfflineModelID(rawValue: "ta-te-kn-ml", title: "泰米尔语 / 泰卢固语等", sizeMB: 37.0, languages: [Language(code: "ta", name: "泰米尔语"), Language(code: "te", name: "泰卢固语"), Language(code: "kn", name: "卡纳达语"), Language(code: "ml", name: "马拉雅拉姆语")]),
        OfflineModelID(rawValue: "tg", title: "塔吉克语", sizeMB: 35.0, languages: [Language(code: "tg", name: "塔吉克语")]),
        OfflineModelID(rawValue: "tk", title: "土库曼语", sizeMB: 35.1, languages: [Language(code: "tk", name: "土库曼语")]),
        OfflineModelID(rawValue: "tr-az", title: "土耳其语 / 阿塞拜疆语", sizeMB: 29.9, languages: [Language(code: "tr", name: "土耳其语"), Language(code: "az", name: "阿塞拜疆语")]),
        OfflineModelID(rawValue: "tt-ba", title: "鞑靼语 / 巴什基尔语", sizeMB: 36.0, languages: [Language(code: "tt", name: "鞑靼语"), Language(code: "ba", name: "巴什基尔语")]),
        OfflineModelID(rawValue: "uz", title: "乌兹别克语", sizeMB: 32.6, languages: [Language(code: "uz-Latn", name: "乌兹别克语（拉丁）"), Language(code: "uz-Cyrl", name: "乌兹别克语（西里尔）"), Language(code: "uz-Latin-Russian", name: "乌兹别克语（拉丁-俄）")]),
    ]

    static var zh: OfflineModelID { languagePacks[0] }
    static var en: OfflineModelID { pack(forLanguageCode: "en") ?? languagePacks[1] }
    static var allCases: [OfflineModelID] { languagePacks + [vad, lid] }

    /// 语言代码 → 推荐语言包（按官方 models.json 的推荐映射）。
    static func pack(forLanguageCode code: String) -> OfflineModelID? {
        let normalized = code.replacingOccurrences(of: "_", with: "-").lowercased()
        switch normalized {
        case "zh", "zh-hans", "zh-hant", "zh-cn", "zh-tw", "zh-hk", "cmn":
            return zh
        case "en":
            return languagePacks.first { $0.rawValue == "en-ru-uk" }
        case "fa":
            return languagePacks.first { $0.rawValue == "fa" }
        case "bn":
            return languagePacks.first { $0.rawValue == "bn" }
        case "ku":
            return languagePacks.first { $0.rawValue == "ku" }
        case "uz":
            return languagePacks.first { $0.rawValue == "uz" }
        case "hi":
            return languagePacks.first { $0.rawValue == "hi-mr-ur" }
        case "no", "nb", "nn":
            return languagePacks.first { $0.rawValue == "nl-sv-no-da-is-af" }
        default:
            if let exact = languagePacks.first(where: { pack in
                pack.languages.contains { $0.code.lowercased() == normalized }
            }) {
                return exact
            }
            if let base = normalized.split(separator: "-").first.map(String.init), base != normalized {
                return pack(forLanguageCode: base)
            }
            return nil
        }
    }

    static func languageName(forCode code: String) -> String {
        let normalized = code.replacingOccurrences(of: "_", with: "-").lowercased()
        switch normalized {
        case "zh", "zh-cn": return "简体中文"
        case "zh-tw", "zh-hk": return "繁体中文"
        case "no", "nb": return "挪威语（书面）"
        case "nn": return "挪威语（新挪威）"
        default: break
        }
        for pack in languagePacks {
            if let lang = pack.languages.first(where: { $0.code.lowercased() == normalized }) {
                return lang.name
            }
        }
        if let base = normalized.split(separator: "-").first.map(String.init), base != normalized {
            for pack in languagePacks {
                if let lang = pack.languages.first(where: { $0.code.lowercased() == base }) {
                    return lang.name
                }
            }
        }
        return code
    }

    /// 全部可选语言（去重，中文/英语在前），录音页选语种用。
    static var allLanguages: [Language] {
        var seen = Set<String>()
        var result: [Language] = []
        for pack in languagePacks {
            for lang in pack.languages where !seen.contains(lang.code) {
                seen.insert(lang.code)
                result.append(lang)
            }
        }
        return result
    }
}

enum RecordingCategory {
    static let presets = ["未分类", "工作会议", "课堂学习", "灵感随记", "个人生活"]
    static let scopeChips = ["全部", "仅标星", "仅标题"]
    static let categoryChips = ["全部分类", "工作会议", "课堂学习", "灵感随记", "个人生活", "未分类"]
    static let filterChips = ["全部", "仅标星", "工作会议", "课堂学习", "灵感随记", "个人生活", "未分类"]
}

enum TranscriptionStatus: String, Codable {
    case pending
    case transcribing
    case completed
    case failed
}

@Model
final class RecordingItem {
    var id: UUID
    var title: String
    var createdAt: Date
    var duration: TimeInterval
    var audioFileName: String?
    var languageCode: String
    var category: String = "未分类"
    var isStarred: Bool
    var isAudioCleaned: Bool
    var transcriptEdited: Bool
    var previewSnippet: String = ""
    var activeQwenTaskID: String = ""
    var activeQwenBaseURL: String = ""
    var activeQwenModel: String = ""
    var transcriptionDurationSeconds: Double = 0
    var transcriptionEngineName: String = ""
    var isManualTitle: Bool = false
    var isDeleted: Bool = false
    var deletedAt: Date? = nil
    var transcriptionStatusRaw: String = "completed"
    var transcriptionError: String = ""
    var waveformSamples: [Float]

    @Relationship(deleteRule: .cascade) var segments: [TranscriptSegment]
    @Relationship(deleteRule: .cascade) var bookmarks: [BookmarkMarker]
    @Relationship(deleteRule: .cascade) var analyses: [AIAnalysisRecord]
    @Relationship(deleteRule: .cascade) var todos: [ActionItem]

    init(
        title: String,
        createdAt: Date = Date(),
        duration: TimeInterval = 0,
        audioFileName: String? = nil,
        languageCode: String = "zh-Hans",
        category: String = "未分类",
        isStarred: Bool = false
    ) {
        self.id = UUID()
        self.title = title
        self.createdAt = createdAt
        self.duration = duration
        self.audioFileName = audioFileName
        self.languageCode = languageCode
        self.category = category
        self.isStarred = isStarred
        self.isAudioCleaned = false
        self.transcriptEdited = false
        self.previewSnippet = ""
        self.isManualTitle = false
        self.isDeleted = false
        self.deletedAt = nil
        self.transcriptionStatusRaw = TranscriptionStatus.pending.rawValue
        self.transcriptionError = ""
        self.waveformSamples = []
        self.segments = []
        self.bookmarks = []
        self.analyses = []
        self.todos = []
    }

    var transcriptionStatus: TranscriptionStatus {
        get { TranscriptionStatus(rawValue: transcriptionStatusRaw) ?? .completed }
        set { transcriptionStatusRaw = newValue.rawValue }
    }

    var hasValidTranscript: Bool {
        guard transcriptionStatus == .completed, !segments.isEmpty else { return false }
        if segments.count == 1, segments[0].text.hasPrefix("转写失败：") {
            return false
        }
        return true
    }

    static func fallbackReadableTitle(for date: Date, category: String, segments: [TranscriptSegment]) -> String {
        let firstValid = segments
            .sorted { $0.startTime < $1.startTime }
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first {
                !$0.isEmpty
                    && !$0.hasPrefix("（未识别到语音）")
                    && !$0.hasPrefix("转写失败：")
                    && !$0.hasPrefix("（备用引擎）")
            }
        if let firstValid {
            let cleaned = firstValid.replacingOccurrences(of: "\n", with: " ")
            if cleaned.count <= 16 {
                return cleaned
            }
            return String(cleaned.prefix(15)) + "…"
        }
        let hour = Calendar.current.component(.hour, from: date)
        let period: String
        switch hour {
        case 5..<12: period = "上午"
        case 12..<14: period = "中午"
        case 14..<18: period = "下午"
        default: period = "晚上"
        }
        let cat = (category.isEmpty || category == "未分类") ? "语音备忘" : category
        return "\(period) · \(cat)"
    }

    func refreshPreviewSnippet() {
        previewSnippet = segments.min(by: { $0.startTime < $1.startTime })?.text ?? ""
    }

    func matchesSearch(_ query: String, titleOnly: Bool = false) -> Bool {
        if title.localizedCaseInsensitiveContains(query) { return true }
        if titleOnly { return false }
        if previewSnippet.localizedCaseInsensitiveContains(query) { return true }
        return segments.contains { $0.text.localizedCaseInsensitiveContains(query) }
    }

    var fullTranscript: String {
        segments
            .sorted { $0.startTime < $1.startTime }
            .map { seg in
                let spk = seg.speakerLabel.isEmpty ? "" : " [\(seg.speakerLabel)]"
                return "[\(formatTime(seg.startTime))]\(spk) \(seg.text)"
            }
            .joined(separator: "\n")
    }

    var audioFileURL: URL? {
        guard let name = audioFileName else { return nil }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Recordings", isDirectory: true).appendingPathComponent(name)
    }
}

@Model
final class TranscriptSegment {
    var id: UUID
    var startTime: TimeInterval
    var endTime: TimeInterval
    var text: String
    var isMarked: Bool
    var speakerLabel: String = ""

    init(startTime: TimeInterval, endTime: TimeInterval, text: String, isMarked: Bool = false, speakerLabel: String = "") {
        self.id = UUID()
        self.startTime = startTime
        self.endTime = endTime
        self.text = text
        self.isMarked = isMarked
        self.speakerLabel = speakerLabel
    }
}

@Model
final class BookmarkMarker {
    var id: UUID
    var timestamp: TimeInterval
    var note: String

    init(timestamp: TimeInterval, note: String = "重点标记") {
        self.id = UUID()
        self.timestamp = timestamp
        self.note = note
    }
}

@Model
final class AIAnalysisRecord {
    var id: UUID
    var templateRaw: String
    var contentMarkdown: String
    var updatedAt: Date

    init(template: AnalysisTemplate, contentMarkdown: String) {
        self.id = UUID()
        self.templateRaw = template.rawValue
        self.contentMarkdown = contentMarkdown
        self.updatedAt = Date()
    }
}

@Model
final class ActionItem {
    var id: UUID
    var title: String
    var isCompleted: Bool
    var syncedToReminders: Bool

    init(title: String, isCompleted: Bool = false, syncedToReminders: Bool = false) {
        self.id = UUID()
        self.title = title
        self.isCompleted = isCompleted
        self.syncedToReminders = syncedToReminders
    }
}

struct DailyReviewCategoryCard: Codable, Identifiable, Hashable {
    var id: String { title }
    var title: String
    var items: [String]
}

@Model
final class DailyJournalNote {
    var id: UUID
    var dayKey: String
    var content: String
    var createdAt: Date
    var updatedAt: Date

    init(dayKey: String, content: String, createdAt: Date = Date()) {
        self.id = UUID()
        self.dayKey = dayKey
        self.content = content
        self.createdAt = createdAt
        self.updatedAt = createdAt
    }
}

@Model
final class DailyReviewRecord {
    var id: UUID
    var dayKey: String
    var overviewMarkdown: String
    var categorySummariesJSON: String
    var sourceCount: Int
    var updatedAt: Date

    init(
        dayKey: String,
        overviewMarkdown: String,
        categorySummaries: [DailyReviewCategoryCard],
        sourceCount: Int
    ) {
        self.id = UUID()
        self.dayKey = dayKey
        self.overviewMarkdown = overviewMarkdown
        self.categorySummariesJSON = Self.encodeCards(categorySummaries)
        self.sourceCount = sourceCount
        self.updatedAt = Date()
    }

    var categoryCards: [DailyReviewCategoryCard] {
        get {
            guard let data = categorySummariesJSON.data(using: .utf8),
                  let cards = try? JSONDecoder().decode([DailyReviewCategoryCard].self, from: data) else {
                return []
            }
            return cards
        }
        set {
            categorySummariesJSON = Self.encodeCards(newValue)
        }
    }

    private static func encodeCards(_ cards: [DailyReviewCategoryCard]) -> String {
        guard let data = try? JSONEncoder().encode(cards),
              let str = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return str
    }
}

private let sharedDayKeyFormatter: DateFormatter = {
    let f = DateFormatter()
    f.calendar = Calendar(identifier: .gregorian)
    f.locale = Locale(identifier: "zh_CN")
    f.dateFormat = "yyyy-MM-dd"
    return f
}()

func dayKeyString(for date: Date) -> String {
    sharedDayKeyFormatter.string(from: date)
}

struct TimelineDateFilter: Equatable {
    let date: Date
    let hour: Int?

    var displayLabel: String {
        let day = dayKeyString(for: date)
        if let hour {
            return String(format: "%@ · %02d:00–%02d:59", day, hour, hour)
        }
        return day
    }
}

func formatTime(_ seconds: TimeInterval) -> String {
    let total = max(Int(seconds), 0)
    let hours = total / 3600
    let mins = (total % 3600) / 60
    let secs = total % 60
    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, mins, secs)
    }
    return String(format: "%02d:%02d", mins, secs)
}

/// 格式化“真实时钟时刻”（例如 14:23:05），支持高频 Canvas 与长列表渲染。
func formatClockTime(base: Date, offset: TimeInterval = 0) -> String {
    let target = base.addingTimeInterval(max(offset, 0))
    let comps = Calendar.current.dateComponents([.hour, .minute, .second], from: target)
    return String(format: "%02d:%02d:%02d", comps.hour ?? 0, comps.minute ?? 0, comps.second ?? 0)
}

/// 列表卡片用的“起始–结束”真实时段（例如 14:23–14:25）。
func formatClockRange(start: Date, duration: TimeInterval) -> String {
    let startComps = Calendar.current.dateComponents([.hour, .minute], from: start)
    let endComps = Calendar.current.dateComponents([.hour, .minute], from: start.addingTimeInterval(max(duration, 0)))
    return String(
        format: "%02d:%02d–%02d:%02d",
        startComps.hour ?? 0, startComps.minute ?? 0,
        endComps.hour ?? 0, endComps.minute ?? 0
    )
}

func formatDisplayTimestamp(offset: TimeInterval, createdAt: Date, preferClock: Bool) -> String {
    preferClock ? formatClockTime(base: createdAt, offset: offset) : formatTime(offset)
}
