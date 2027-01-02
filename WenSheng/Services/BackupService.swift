import Foundation
import SwiftData
import Combine
import CryptoKit
import UIKit

enum BackupContentMode: String, CaseIterable, Codable, Identifiable {
    case textOnly = "仅文字"
    case audioOnly = "仅录音"
    case both = "文字和录音都备份"

    var id: String { rawValue }

    var includesText: Bool {
        self == .textOnly || self == .both
    }

    var includesAudio: Bool {
        self == .audioOnly || self == .both
    }
}

private struct BackupItemFingerprint: Codable, Equatable {
    var textSignature: String
    var audioFileName: String
}

private struct BackupManifest: Codable {
    var recordingRecords: [String: BackupItemFingerprint] = [:]
    var dayReviewSignatures: [String: String] = [:]
}

struct BackupRunReport {
    let textCount: Int
    let audioCount: Int
    let reviewDayCount: Int
    let destinationLabel: String
    let skippedReason: String?

    var summaryText: String {
        if let skippedReason {
            return skippedReason
        }
        if textCount == 0 && audioCount == 0 && reviewDayCount == 0 {
            return "已是最新，无需增量写入（\(destinationLabel)）"
        }
        var parts: [String] = []
        if textCount > 0 { parts.append("\(textCount) 条文字") }
        if audioCount > 0 { parts.append("\(audioCount) 个录音") }
        if reviewDayCount > 0 { parts.append("\(reviewDayCount) 天回顾") }
        return "已增量备份 \(parts.joined(separator: "、")) 到 \(destinationLabel)"
    }
}

/// 每日增量自动备份服务：支持默认写入「文件 -> 我的 iPhone -> 闻声/WenShengBackups」，
/// 或通过系统文件夹选择器绑定「iCloud 云盘」等任意目录（无需付费开发者 iCloud Entitlements）。
@MainActor
final class BackupService: ObservableObject {
    @Published var autoDailyBackupEnabled: Bool {
        didSet { UserDefaults.standard.set(autoDailyBackupEnabled, forKey: Self.autoEnabledKey) }
    }
    @Published var contentMode: BackupContentMode {
        didSet { UserDefaults.standard.set(contentMode.rawValue, forKey: Self.contentModeKey) }
    }
    @Published var customFolderName: String {
        didSet { UserDefaults.standard.set(customFolderName, forKey: Self.customFolderNameKey) }
    }
    @Published var lastBackupDayKey: String {
        didSet { UserDefaults.standard.set(lastBackupDayKey, forKey: Self.lastDayKey) }
    }
    @Published var lastBackupTime: Date? {
        didSet {
            if let lastBackupTime {
                UserDefaults.standard.set(lastBackupTime.timeIntervalSince1970, forKey: Self.lastTimeKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.lastTimeKey)
            }
        }
    }
    @Published var lastBackupStatus: String {
        didSet { UserDefaults.standard.set(lastBackupStatus, forKey: Self.lastStatusKey) }
    }
    @Published var isBackingUp = false

    private static let autoEnabledKey = "backup_auto_daily_enabled_v1"
    private static let contentModeKey = "backup_content_mode_v1"
    private static let bookmarkKey = "backup_custom_folder_bookmark_v1"
    private static let customFolderNameKey = "backup_custom_folder_name_v1"
    private static let lastDayKey = "backup_last_day_key_v1"
    private static let lastTimeKey = "backup_last_time_v1"
    private static let lastStatusKey = "backup_last_status_v1"

    private static let timeHMFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HHmm"
        return f
    }()

    private static let fullTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    init() {
        if UserDefaults.standard.object(forKey: Self.autoEnabledKey) == nil {
            self.autoDailyBackupEnabled = true
        } else {
            self.autoDailyBackupEnabled = UserDefaults.standard.bool(forKey: Self.autoEnabledKey)
        }
        let savedMode = UserDefaults.standard.string(forKey: Self.contentModeKey) ?? BackupContentMode.textOnly.rawValue
        self.contentMode = BackupContentMode(rawValue: savedMode) ?? .textOnly
        self.customFolderName = UserDefaults.standard.string(forKey: Self.customFolderNameKey) ?? ""
        self.lastBackupDayKey = UserDefaults.standard.string(forKey: Self.lastDayKey) ?? ""
        let ts = UserDefaults.standard.double(forKey: Self.lastTimeKey)
        self.lastBackupTime = ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        self.lastBackupStatus = UserDefaults.standard.string(forKey: Self.lastStatusKey) ?? "尚未执行备份"
    }

    var hasCustomFolder: Bool {
        UserDefaults.standard.data(forKey: Self.bookmarkKey) != nil && !customFolderName.isEmpty
    }

    var destinationDisplayName: String {
        hasCustomFolder ? customFolderName : "文件 App · 我的 iPhone/闻声/WenShengBackups"
    }

    func setCustomFolder(url: URL) throws {
        let needsAccess = url.startAccessingSecurityScopedResource()
        defer {
            if needsAccess { url.stopAccessingSecurityScopedResource() }
        }
        let data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(data, forKey: Self.bookmarkKey)
        let isICloud = url.path.contains("Mobile Documents") || url.path.contains("CloudDocs")
        let label = isICloud ? "iCloud 云盘 / \(url.lastPathComponent)" : "文件 / \(url.lastPathComponent)"
        customFolderName = label
    }

    func clearCustomFolder() {
        UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
        customFolderName = ""
    }

    /// 跨天或当日尚未完成自动备份时调用；也可在有新增转写后自动做轻量化当日增量同步。
    func runDailyAutoBackupIfNeeded(modelContext: ModelContext, forceTodayIncremental: Bool = false) async {
        guard autoDailyBackupEnabled, !isBackingUp else { return }
        let todayKey = dayKeyString(for: Date())
        if !forceTodayIncremental && lastBackupDayKey == todayKey {
            return
        }
        _ = await performBackup(modelContext: modelContext, isAutomatic: true)
    }

    @discardableResult
    func performBackup(modelContext: ModelContext, isAutomatic: Bool) async -> BackupRunReport {
        guard !isBackingUp else {
            return BackupRunReport(textCount: 0, audioCount: 0, reviewDayCount: 0, destinationLabel: destinationDisplayName, skippedReason: "备份正在进行中")
        }
        isBackingUp = true
        defer { isBackingUp = false }

        do {
            let recordings = (try? modelContext.fetch(FetchDescriptor<RecordingItem>())) ?? []
            let notes = (try? modelContext.fetch(FetchDescriptor<DailyJournalNote>())) ?? []
            let reviews = (try? modelContext.fetch(FetchDescriptor<DailyReviewRecord>())) ?? []

            let activeRecordings = recordings.filter { !$0.isDeleted }
            let report = try executeBackupWrite(
                recordings: activeRecordings,
                notes: notes,
                reviews: reviews,
                mode: contentMode
            )

            let now = Date()
            lastBackupDayKey = dayKeyString(for: now)
            lastBackupTime = now
            lastBackupStatus = "\(Self.fullTimeFormatter.string(from: now)) · \(report.summaryText)"
            return report
        } catch {
            let prefix = isAutomatic ? "自动备份失败" : "备份失败"
            lastBackupStatus = "\(prefix)：\(error.localizedDescription)"
            return BackupRunReport(
                textCount: 0,
                audioCount: 0,
                reviewDayCount: 0,
                destinationLabel: destinationDisplayName,
                skippedReason: lastBackupStatus
            )
        }
    }

    // MARK: - 内部文件写入

    private func resolveDestinationURL() throws -> (url: URL, isSecurityScoped: Bool, label: String) {
        if let bookmarkData = UserDefaults.standard.data(forKey: Self.bookmarkKey) {
            var isStale = false
            let resolved = try URL(resolvingBookmarkData: bookmarkData, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale)
            if isStale {
                let accessed = resolved.startAccessingSecurityScopedResource()
                defer { if accessed { resolved.stopAccessingSecurityScopedResource() } }
                if let refreshed = try? resolved.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                    UserDefaults.standard.set(refreshed, forKey: Self.bookmarkKey)
                }
            }
            return (resolved, true, customFolderName.isEmpty ? resolved.lastPathComponent : customFolderName)
        }

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let defaultDir = docs.appendingPathComponent("WenShengBackups", isDirectory: true)
        try FileManager.default.createDirectory(at: defaultDir, withIntermediateDirectories: true)
        return (defaultDir, false, "文件 App/WenShengBackups")
    }

    private func manifestURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        return appSupport.appendingPathComponent("WenShengBackupManifest.json")
    }

    private func loadManifest() -> BackupManifest {
        let url = manifestURL()
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(BackupManifest.self, from: data) else {
            return BackupManifest()
        }
        return decoded
    }

    private func saveManifest(_ manifest: BackupManifest) {
        guard let data = try? JSONEncoder().encode(manifest) else { return }
        try? data.write(to: manifestURL(), options: .atomic)
    }

    private func executeBackupWrite(
        recordings: [RecordingItem],
        notes: [DailyJournalNote],
        reviews: [DailyReviewRecord],
        mode: BackupContentMode
    ) throws -> BackupRunReport {
        let target = try resolveDestinationURL()
        let rootURL = target.url
        let scoped = target.isSecurityScoped ? rootURL.startAccessingSecurityScopedResource() : false
        defer {
            if scoped { rootURL.stopAccessingSecurityScopedResource() }
        }

        let fm = FileManager.default
        if !fm.fileExists(atPath: rootURL.path) {
            try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        }

        var manifest = loadManifest()
        var textCount = 0
        var audioCount = 0
        var reviewDayCount = 0

        for item in recordings {
            let key = item.id.uuidString
            var record = manifest.recordingRecords[key] ?? BackupItemFingerprint(textSignature: "", audioFileName: "")
            let dayFolder = rootURL.appendingPathComponent(dayKeyString(for: item.createdAt), isDirectory: true)
            let safeBase = Self.sanitizedFileBase("\(Self.timeHMFormatter.string(from: item.createdAt))_\(item.title)")

            if mode.includesText && (item.hasValidTranscript || !item.analyses.isEmpty || !item.todos.isEmpty) {
                let markdown = buildRecordingMarkdown(item)
                let signature = "\(item.title)|\(item.category)|\(item.isStarred)|\(Self.stableDigest(markdown))"
                if record.textSignature != signature {
                    let textDir = dayFolder.appendingPathComponent("文字", isDirectory: true)
                    try fm.createDirectory(at: textDir, withIntermediateDirectories: true)
                    let fileURL = textDir.appendingPathComponent("\(safeBase).md")
                    try markdown.write(to: fileURL, atomically: true, encoding: .utf8)
                    record.textSignature = signature
                    textCount += 1
                }
            }

            if mode.includesAudio,
               let srcURL = item.audioFileURL,
               let fileName = item.audioFileName,
               fm.fileExists(atPath: srcURL.path),
               record.audioFileName != fileName {
                let audioDir = dayFolder.appendingPathComponent("录音", isDirectory: true)
                try fm.createDirectory(at: audioDir, withIntermediateDirectories: true)
                let ext = srcURL.pathExtension.isEmpty ? "m4a" : srcURL.pathExtension
                let destURL = audioDir.appendingPathComponent("\(safeBase).\(ext)")
                if fm.fileExists(atPath: destURL.path) {
                    try? fm.removeItem(at: destURL)
                }
                try fm.copyItem(at: srcURL, to: destURL)
                record.audioFileName = fileName
                audioCount += 1
            }

            manifest.recordingRecords[key] = record
        }

        if mode.includesText {
            let notesByDay = Dictionary(grouping: notes, by: { $0.dayKey })
            let reviewsByDay = Dictionary(uniqueKeysWithValues: reviews.map { ($0.dayKey, $0) })
            let allDayKeys = Set(notesByDay.keys).union(reviewsByDay.keys)

            for dayKey in allDayKeys {
                let dayNotes = (notesByDay[dayKey] ?? []).sorted { $0.createdAt < $1.createdAt }
                let review = reviewsByDay[dayKey]
                let markdown = buildDailyReviewMarkdown(dayKey: dayKey, review: review, notes: dayNotes)
                guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }

                let sig = Self.stableDigest(markdown)
                if manifest.dayReviewSignatures[dayKey] != sig {
                    let textDir = rootURL
                        .appendingPathComponent(dayKey, isDirectory: true)
                        .appendingPathComponent("文字", isDirectory: true)
                    try fm.createDirectory(at: textDir, withIntermediateDirectories: true)
                    let fileURL = textDir.appendingPathComponent("每日回顾与手记.md")
                    try markdown.write(to: fileURL, atomically: true, encoding: .utf8)
                    manifest.dayReviewSignatures[dayKey] = sig
                    reviewDayCount += 1
                }
            }
        }

        saveManifest(manifest)
        return BackupRunReport(
            textCount: textCount,
            audioCount: audioCount,
            reviewDayCount: reviewDayCount,
            destinationLabel: target.label,
            skippedReason: nil
        )
    }

    private func buildRecordingMarkdown(_ item: RecordingItem) -> String {
        var lines: [String] = []
        lines.append("# \(item.title)")
        lines.append("")
        lines.append("- **时间**：\(Self.fullTimeFormatter.string(from: item.createdAt))")
        lines.append("- **时长**：\(formatTime(item.duration))")
        lines.append("- **分类**：\(item.category)")
        lines.append("- **语种**：\(item.languageCode == "auto" ? "自动识别" : OfflineModelID.languageName(forCode: item.languageCode))")
        if item.isStarred {
            lines.append("- **标星**：重点记录")
        }
        if !item.transcriptionEngineName.isEmpty {
            lines.append("- **识别引擎**：\(item.transcriptionEngineName)")
        }
        lines.append("")

        if !item.analyses.isEmpty {
            lines.append("## AI 摘要")
            for record in item.analyses.sorted(by: { $0.updatedAt > $1.updatedAt }) {
                lines.append("### \(record.templateRaw)")
                lines.append(record.contentMarkdown)
                lines.append("")
            }
        }

        if !item.todos.isEmpty {
            lines.append("## 待办事项")
            for todo in item.todos {
                lines.append("- [\(todo.isCompleted ? "x" : " ")] \(todo.title)")
            }
            lines.append("")
        }

        if !item.bookmarks.isEmpty {
            lines.append("## 重点标记")
            for bm in item.bookmarks.sorted(by: { $0.timestamp < $1.timestamp }) {
                lines.append("- [\(formatClockTime(base: item.createdAt, offset: bm.timestamp))] \(bm.note)")
            }
            lines.append("")
        }

        if !item.segments.isEmpty {
            lines.append("## 逐字稿")
            for seg in item.segments.sorted(by: { $0.startTime < $1.startTime }) {
                let ts = formatClockTime(base: item.createdAt, offset: seg.startTime)
                let spk = seg.speakerLabel.isEmpty ? "" : " **[\(seg.speakerLabel)]**"
                lines.append("- `\(ts)`\(spk) \(seg.text)")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    private func buildDailyReviewMarkdown(
        dayKey: String,
        review: DailyReviewRecord?,
        notes: [DailyJournalNote]
    ) -> String {
        var lines: [String] = ["# \(dayKey) 每日回顾与手记", ""]
        if let review {
            if !review.overviewMarkdown.isEmpty {
                lines.append("## 当日概览")
                lines.append(review.overviewMarkdown)
                lines.append("")
            }
            for card in review.categoryCards {
                lines.append("## \(card.title)")
                for (idx, item) in card.items.enumerated() {
                    lines.append("\(idx + 1). \(item)")
                }
                lines.append("")
            }
        }
        if !notes.isEmpty {
            lines.append("## 当日手记")
            for note in notes {
                lines.append("- **\(Self.timeHMFormatter.string(from: note.updatedAt))**：\(note.content)")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    private static func stableDigest(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func sanitizedFileBase(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let parts = raw.components(separatedBy: invalid)
        let joined = parts.joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = String(joined.prefix(48))
        return clipped.isEmpty ? "录音" : clipped
    }
}
