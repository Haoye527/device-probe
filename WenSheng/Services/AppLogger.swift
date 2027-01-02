import Foundation
import Combine

enum AppLogLevel: String, Codable, CaseIterable, Identifiable, Sendable {
    case info = "信息"
    case warning = "警告"
    case error = "错误"

    var id: String { rawValue }
}

enum AppLogCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case transcription = "转写"
    case network = "网络"
    case ai = "AI"
    case backup = "备份"
    case recorder = "录音"
    case system = "系统"

    var id: String { rawValue }
}

struct AppLogEntry: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let timestamp: Date
    let level: AppLogLevel
    let category: AppLogCategory
    let message: String
    let detail: String

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        level: AppLogLevel,
        category: AppLogCategory,
        message: String,
        detail: String = ""
    ) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.message = message
        self.detail = detail
    }
}

struct TranscriptionTelemetryRecord: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let timestamp: Date
    let recordingTitle: String
    let audioDuration: TimeInterval
    let engineName: String
    let totalSeconds: Double
    let asrSeconds: Double
    let aiCorrectSeconds: Double
    let compressSeconds: Double
    let aiTitleSeconds: Double
    let sliceCount: Int
    let rateLimit429Count: Int
    let retryCount: Int
    let endpointSummary: String
    let succeeded: Bool
    let errorMessage: String

    var speedMultiplier: Double {
        totalSeconds > 0.1 ? audioDuration / totalSeconds : 0
    }
}

/// 全局脱敏结构化日志与转写分阶段耗时分析服务：
/// - 严禁写入 API Key、Token 或录音正文隐私；仅记录耗时、切片数、HTTP 状态、限流与事件摘要；
/// - 持久化在 `Application Support/WenShengLogs/`，支持实时检索、分段耗时可视化与 AI 瓶颈分析。
final class AppLogger: ObservableObject, @unchecked Sendable {
    static let shared = AppLogger()

    @Published private(set) var entries: [AppLogEntry] = []
    @Published private(set) var telemetryRecords: [TranscriptionTelemetryRecord] = []

    private let ioQueue = DispatchQueue(label: "com.wensheng.applogger", qos: .utility)
    private let lock = NSLock()
    private var cachedEntries: [AppLogEntry] = []
    private var cachedTelemetry: [TranscriptionTelemetryRecord] = []

    private static let maxEntries = 1200
    private static let maxTelemetry = 60

    private static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    private init() {
        loadFromDisk()
    }

    static func log(
        _ level: AppLogLevel,
        category: AppLogCategory,
        _ message: String,
        detail: String = ""
    ) {
        shared.append(AppLogEntry(level: level, category: category, message: message, detail: detail))
    }

    static func recordTranscription(_ record: TranscriptionTelemetryRecord) {
        shared.appendTelemetry(record)
    }

    func clearAll() {
        lock.lock()
        cachedEntries.removeAll()
        cachedTelemetry.removeAll()
        lock.unlock()

        ioQueue.async {
            let dir = Self.logsDirectory()
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("events.json"))
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("telemetry.json"))
        }

        Task { @MainActor in
            self.entries = []
            self.telemetryRecords = []
        }
    }

    /// 导出完全脱敏的诊断文本，用于分享或交给 AI 做性能/错误瓶颈分析。
    func buildDiagnosticReport(limitLogs: Int = 120) -> String {
        lock.lock()
        let snapEntries = cachedEntries
        let snapTelemetry = cachedTelemetry
        lock.unlock()

        var lines: [String] = ["# 闻声运行诊断报告", ""]
        lines.append("## 1. 最近转写分阶段耗时（共 \(snapTelemetry.count) 条）")
        if snapTelemetry.isEmpty {
            lines.append("- 暂无转写性能埋点（完成新转写后自动记录）")
        } else {
            for rec in snapTelemetry.prefix(15) {
                let ts = Self.timestampFormatter.string(from: rec.timestamp)
                let status = rec.succeeded ? "成功" : "失败(\(rec.errorMessage))"
                lines.append(
                    "- [\(ts)] 《\(rec.recordingTitle)》｜\(rec.engineName)｜音频 \(formatTime(rec.audioDuration))｜总耗时 \(formatTime(rec.totalSeconds)) (\(String(format: "%.1fx", rec.speedMultiplier)))｜\(status)"
                )
                lines.append(
                    "  阶段拆解：ASR \(formatTime(rec.asrSeconds)) / AI纠错 \(formatTime(rec.aiCorrectSeconds)) / 压缩 \(formatTime(rec.compressSeconds)) / 起名 \(formatTime(rec.aiTitleSeconds))｜切片 \(rec.sliceCount) 个｜429限流 \(rec.rateLimit429Count) 次｜重试 \(rec.retryCount) 次"
                )
                if !rec.endpointSummary.isEmpty {
                    lines.append("  节点分布：\(rec.endpointSummary)")
                }
            }
        }

        lines.append("")
        let warnErr = snapEntries.filter { $0.level != .info }
        lines.append("## 2. 警告与错误汇总（共 \(warnErr.count) 条）")
        if warnErr.isEmpty {
            lines.append("- 近期无警告或错误日志")
        } else {
            for e in warnErr.prefix(40) {
                let ts = Self.timestampFormatter.string(from: e.timestamp)
                let det = e.detail.isEmpty ? "" : " — \(e.detail)"
                lines.append("- [\(ts)][\(e.level.rawValue)][\(e.category.rawValue)] \(e.message)\(det)")
            }
        }

        lines.append("")
        lines.append("## 3. 最近事件流水（最新 \(min(limitLogs, snapEntries.count)) 条）")
        for e in snapEntries.prefix(limitLogs) {
            let ts = Self.timestampFormatter.string(from: e.timestamp)
            let det = e.detail.isEmpty ? "" : " | \(e.detail)"
            lines.append("- [\(ts)][\(e.level.rawValue)][\(e.category.rawValue)] \(e.message)\(det)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - 内部存储

    private func append(_ entry: AppLogEntry) {
        lock.lock()
        cachedEntries.insert(entry, at: 0)
        if cachedEntries.count > Self.maxEntries {
            cachedEntries.removeLast(cachedEntries.count - Self.maxEntries)
        }
        let snapshot = cachedEntries
        lock.unlock()

        persistEntries(snapshot)
        Task { @MainActor in
            self.entries = snapshot
        }
    }

    private func appendTelemetry(_ record: TranscriptionTelemetryRecord) {
        lock.lock()
        cachedTelemetry.insert(record, at: 0)
        if cachedTelemetry.count > Self.maxTelemetry {
            cachedTelemetry.removeLast(cachedTelemetry.count - Self.maxTelemetry)
        }
        let snapshot = cachedTelemetry
        lock.unlock()

        persistTelemetry(snapshot)
        Task { @MainActor in
            self.telemetryRecords = snapshot
        }
    }

    private static func logsDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = appSupport.appendingPathComponent("WenShengLogs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func loadFromDisk() {
        ioQueue.async {
            let dir = Self.logsDirectory()
            let decoder = JSONDecoder()
            let loadedEntries = (try? Data(contentsOf: dir.appendingPathComponent("events.json")))
                .flatMap { try? decoder.decode([AppLogEntry].self, from: $0) } ?? []
            let loadedTelemetry = (try? Data(contentsOf: dir.appendingPathComponent("telemetry.json")))
                .flatMap { try? decoder.decode([TranscriptionTelemetryRecord].self, from: $0) } ?? []

            self.lock.lock()
            self.cachedEntries = loadedEntries
            self.cachedTelemetry = loadedTelemetry
            self.lock.unlock()

            Task { @MainActor in
                self.entries = loadedEntries
                self.telemetryRecords = loadedTelemetry
            }
        }
    }

    private func persistEntries(_ snapshot: [AppLogEntry]) {
        ioQueue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            let url = Self.logsDirectory().appendingPathComponent("events.json")
            try? data.write(to: url, options: .atomic)
        }
    }

    private func persistTelemetry(_ snapshot: [TranscriptionTelemetryRecord]) {
        ioQueue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            let url = Self.logsDirectory().appendingPathComponent("telemetry.json")
            try? data.write(to: url, options: .atomic)
        }
    }
}
