import SwiftUI
import SwiftData
import UIKit

struct InsightsView: View {
    private struct InsightMessage: Identifiable, Equatable, Codable {
        enum Role: String, Equatable, Codable {
            case user
            case assistant
        }
        let id: UUID
        let role: Role
        var content: String

        init(id: UUID = UUID(), role: Role, content: String) {
            self.id = id
            self.role = role
            self.content = content
        }
    }

    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var aiService: AIService
    @EnvironmentObject private var queueManager: TranscriptionQueueManager
    @Query(sort: \RecordingItem.createdAt, order: .reverse) private var allRecordings: [RecordingItem]

    @State private var scope = 0 // 0: 今天, 1: 近 7 天, 2: 仅看标星
    @State private var question = ""
    @State private var messages: [InsightMessage] = []
    @State private var isLoading = false
    @State private var activeTask: Task<Void, Never>?
    @State private var toastTip: String?
    @FocusState private var isInputFocused: Bool

    private static let historyStorageKey = "insights_chat_history_v1"

    private let quickPrompts = [
        "整理今天的结构化总结报告",
        "列出本周未完成事项与行动表",
        "对比最近标星录音的核心决策"
    ]

    private var activeRecordings: [RecordingItem] {
        allRecordings.filter { !$0.isDeleted }
    }

    private var scopedRecordings: [RecordingItem] {
        let now = Date()
        switch scope {
        case 0:
            return activeRecordings.filter { Calendar.current.isDateInToday($0.createdAt) }
        case 1:
            let weekAgo = Calendar.current.date(byAdding: .day, value: -7, to: now) ?? now
            return activeRecordings.filter { $0.createdAt >= weekAgo }
        default:
            return activeRecordings.filter { $0.isStarred }
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                PrimaryTabHeader(title: "洞察") {
                    HStack(spacing: 8) {
                        if let toastTip {
                            Text(toastTip)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(AppTheme.accent)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(AppTheme.accent.opacity(0.10), in: Capsule())
                        }
                        if !messages.isEmpty {
                            Button {
                                activeTask?.cancel()
                                activeTask = nil
                                isLoading = false
                                messages = []
                                persistMessages()
                            } label: {
                                Text("清空")
                                    .font(.subheadline.weight(.medium))
                                    .padding(.horizontal, 14)
                                    .frame(height: 34)
                                    .background(AppTheme.cardSurface, in: Capsule())
                                    .overlay(Capsule().stroke(AppTheme.borderSubtle, lineWidth: 0.8))
                                    .foregroundStyle(.primary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                HStack(spacing: 8) {
                    Picker("范围", selection: $scope) {
                        Text("今天").tag(0)
                        Text("近 7 天").tag(1)
                        Text("仅看标星").tag(2)
                    }
                    .pickerStyle(.segmented)

                    Text("\(scopedRecordings.count) 条")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(AppTheme.cardSurface, in: Capsule())
                }
                .padding(.horizontal, 16)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(quickPrompts, id: \.self) { chip in
                            Button {
                                question = chip
                                askAI()
                            } label: {
                                Text(chip)
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(AppTheme.accent.opacity(0.10), in: Capsule())
                                    .foregroundStyle(AppTheme.accent)
                            }
                            .buttonStyle(.plain)
                            .fixedSize(horizontal: true, vertical: false)
                            .disabled(isLoading)
                        }
                    }
                    .padding(.horizontal, 16)
                }

                ScrollViewReader { proxy in
                    ScrollView {
                        if messages.isEmpty {
                            ContentUnavailableView(
                                "向你的语音记忆库提问",
                                systemImage: "sparkles",
                                description: Text("当前范围包含 \(scopedRecordings.count) 条记录，支持生成结构化 Markdown 文档、导出与存为手记")
                            )
                            .padding(.top, 32)
                        } else {
                            LazyVStack(alignment: .leading, spacing: 12) {
                                ForEach(messages) { msg in
                                    messageBubble(msg)
                                }
                                Color.clear.frame(height: 4).id("insights_bottom")
                            }
                            .padding(.horizontal, 16)
                        }
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .onTapGesture {
                        isInputFocused = false
                    }
                    .onChange(of: messages) { _, _ in
                        withAnimation(.easeOut(duration: 0.15)) {
                            proxy.scrollTo("insights_bottom", anchor: .bottom)
                        }
                    }
                }

                composerBar
            }
            .background(AppTheme.pageBackground)
            .toolbar(.hidden, for: .navigationBar)
            .onAppear {
                if messages.isEmpty {
                    loadPersistedMessages()
                }
            }
        }
    }

    private var composerBar: some View {
        let trimmedEmpty = question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(alignment: .bottom, spacing: 8) {
            TextField("问问闻声 AI（支持生成结构化文档）...", text: $question, axis: .vertical)
                .lineLimit(1...4)
                .font(.body)
                .focused($isInputFocused)
                .padding(.leading, 8)
                .padding(.vertical, 6)

            if isLoading {
                Button {
                    activeTask?.cancel()
                    activeTask = nil
                    isLoading = false
                    persistMessages()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(AppTheme.danger, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("停止生成")
            } else {
                Button {
                    isInputFocused = false
                    askAI()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(trimmedEmpty ? Color.secondary : AppTheme.inkForeground)
                        .frame(width: 34, height: 34)
                        .background(
                            trimmedEmpty ? Color.secondary.opacity(0.18) : AppTheme.ink,
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .disabled(trimmedEmpty)
                .accessibilityLabel("发送问题")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(AppTheme.cardSurface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(isInputFocused ? AppTheme.accent.opacity(0.45) : AppTheme.borderSubtle, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.06), radius: 8, y: 2)
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, queueManager.hasBottomHUD ? 80 : 10)
    }

    private struct InsightCitation: Identifiable {
        let id: String
        let recording: RecordingItem
        let seekTime: TimeInterval?
        let label: String
    }

    @ViewBuilder
    private func messageBubble(_ msg: InsightMessage) -> some View {
        let citations = msg.role == .assistant ? extractCitations(from: msg.content) : []
        let displayMD = cleanedDisplayContent(msg.content, hasExtractedCitations: !citations.isEmpty)

        HStack {
            if msg.role == .user { Spacer(minLength: 36) }
            VStack(alignment: .leading, spacing: 10) {
                if msg.role == .assistant && msg.content.isEmpty && isLoading {
                    ProgressView("正在整理生成文档...")
                        .controlSize(.small)
                } else if msg.role == .assistant {
                    if !citations.isEmpty {
                        citationStrip(citations)
                    }
                    MarkdownBlockView(source: displayMD)

                    if !isLoading, !displayMD.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Divider()
                        documentActionBar(markdown: displayMD)
                    }
                } else {
                    Text(msg.content)
                        .font(.body)
                }
            }
            .padding(13)
            .background(
                msg.role == .user ? AppTheme.ink.opacity(0.08) : AppTheme.cardSurface,
                in: RoundedRectangle(cornerRadius: 15, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .stroke(AppTheme.borderSubtle, lineWidth: msg.role == .assistant ? 0.8 : 0)
            )
            if msg.role == .assistant { Spacer(minLength: 10) }
        }
    }

    private func documentActionBar(markdown: String) -> some View {
        HStack(spacing: 12) {
            Button {
                UIPasteboard.general.string = markdown
                showToast("已复制 Markdown")
            } label: {
                Label("复制 MD", systemImage: "doc.on.doc")
                    .font(.caption2.weight(.medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)

            Button {
                UIPasteboard.general.string = stripMarkdownSyntax(markdown)
                showToast("已复制纯文本")
            } label: {
                Label("纯文本", systemImage: "text.alignleft")
                    .font(.caption2.weight(.medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)

            ShareLink(item: markdown, subject: Text("闻声洞察文档")) {
                Label("导出", systemImage: "square.and.arrow.up")
                    .font(.caption2.weight(.medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)

            Spacer()

            Button {
                let note = DailyJournalNote(dayKey: dayKeyString(for: Date()), content: stripMarkdownSyntax(markdown))
                modelContext.insert(note)
                try? modelContext.save()
                showToast("已存为今日手记")
            } label: {
                Label("存手记", systemImage: "note.text.badge.plus")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(AppTheme.accent.opacity(0.10), in: Capsule())
                    .foregroundStyle(AppTheme.accent)
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func citationStrip(_ citations: [InsightCitation]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(citations) { citation in
                    NavigationLink(
                        destination: RecordingDetailView(
                            recording: citation.recording,
                            initialSeekTime: citation.seekTime
                        )
                    ) {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up.right.circle.fill")
                                .font(.caption2)
                            Text(citation.label)
                                .font(.caption2.weight(.medium))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(AppTheme.accent.opacity(0.12), in: Capsule())
                        .foregroundStyle(AppTheme.accent)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func showToast(_ text: String) {
        toastTip = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if toastTip == text {
                toastTip = nil
            }
        }
    }

    private func stripMarkdownSyntax(_ md: String) -> String {
        md.components(separatedBy: .newlines).map { line in
            var s = line.trimmingCharacters(in: .whitespaces)
            for prefix in ["### ", "## ", "# ", "> ", "- [ ] ", "- [x] ", "- [X] ", "* [ ] ", "* [x] ", "* [X] "] {
                if s.hasPrefix(prefix) {
                    s = String(s.dropFirst(prefix.count))
                }
            }
            s = s.replacingOccurrences(of: "**", with: "")
            s = s.replacingOccurrences(of: "`", with: "")
            return s
        }.joined(separator: "\n")
    }

    private func cleanedDisplayContent(_ content: String, hasExtractedCitations: Bool) -> String {
        guard hasExtractedCitations,
              let regex = try? NSRegularExpression(pattern: "\\s*【[^】]+\\s+00:00】") else {
            return content
        }
        let range = NSRange(location: 0, length: (content as NSString).length)
        return regex.stringByReplacingMatches(in: content, range: range, withTemplate: "")
    }

    /// 从回答文本的 `【标题 mm:ss】` / `【标题 HH:mm:ss】` 中解析并匹配本机录音与跳转时刻。
    private func extractCitations(from content: String) -> [InsightCitation] {
        guard !content.isEmpty, !activeRecordings.isEmpty else { return [] }
        let sortedRecordings = activeRecordings.sorted { $0.title.count > $1.title.count }
        guard let bracketRegex = try? NSRegularExpression(pattern: "【([^】]+)】") else { return [] }

        let nsContent = content as NSString
        let matches = bracketRegex.matches(in: content, range: NSRange(location: 0, length: nsContent.length))
        var results: [InsightCitation] = []
        var seen: Set<String> = []

        for match in matches where match.numberOfRanges >= 2 {
            let inner = nsContent.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let matchedRecording = sortedRecordings.first(where: { inner.contains($0.title) }) else {
                continue
            }
            let remainder = inner.replacingOccurrences(of: matchedRecording.title, with: "")
            let parsed = parseFirstTimestamp(in: remainder, recording: matchedRecording)
            let dedupKey = "\(matchedRecording.id.uuidString)_\(parsed.map { Int($0) } ?? -1)"
            guard !seen.contains(dedupKey) else { continue }
            seen.insert(dedupKey)

            let label: String
            if let t = parsed {
                label = "\(matchedRecording.title) · \(formatTime(t))"
            } else {
                label = matchedRecording.title
            }
            results.append(InsightCitation(id: dedupKey, recording: matchedRecording, seekTime: parsed, label: label))
        }
        return results
    }

    private func parseFirstTimestamp(in text: String, recording: RecordingItem) -> TimeInterval? {
        guard let timeRegex = try? NSRegularExpression(pattern: "(\\d{1,2}):(\\d{2})(?::(\\d{2}))?") else { return nil }
        let nsText = text as NSString
        guard let match = timeRegex.firstMatch(in: text, range: NSRange(location: 0, length: nsText.length)) else {
            return nil
        }
        let first = Int(nsText.substring(with: match.range(at: 1))) ?? 0
        let second = Int(nsText.substring(with: match.range(at: 2))) ?? 0
        let hasThird = match.range(at: 3).location != NSNotFound
        let third = hasThird ? (Int(nsText.substring(with: match.range(at: 3))) ?? 0) : 0

        let rawSeconds = TimeInterval(hasThird ? (first * 3600 + second * 60 + third) : (first * 60 + second))
        if hasThird && rawSeconds > recording.duration + 1 {
            let cal = Calendar.current
            let comps = cal.dateComponents([.hour, .minute, .second], from: recording.createdAt)
            let startOfDaySec = TimeInterval((comps.hour ?? 0) * 3600 + (comps.minute ?? 0) * 60 + (comps.second ?? 0))
            var delta = rawSeconds - startOfDaySec
            if delta < 0 { delta += 86400 }
            if delta >= 0 && delta <= recording.duration + 10 {
                return min(delta, recording.duration)
            }
        }
        return min(max(rawSeconds, 0), max(recording.duration, 0))
    }

    private func buildBoundedContext(maxCharacters: Int = 32_000) -> String {
        let validItems = scopedRecordings.filter { $0.hasValidTranscript || !$0.analyses.isEmpty }
        guard !validItems.isEmpty else { return "" }

        let dateFmt = DateFormatter()
        dateFmt.dateFormat = "MM-dd HH:mm"

        var chunks: [String] = []
        var total = 0
        var itemsNeedingTranscript: [RecordingItem] = []

        for item in validItems {
            var parts = ["【\(item.title)】(\(dateFmt.string(from: item.createdAt)), 时长 \(formatTime(item.duration)))"]
            if !item.analyses.isEmpty {
                for rec in item.analyses {
                    parts.append("[\(rec.templateRaw)]\n\(rec.contentMarkdown)")
                }
            } else {
                itemsNeedingTranscript.append(item)
            }
            if !item.bookmarks.isEmpty {
                let marks = item.bookmarks.sorted { $0.timestamp < $1.timestamp }.map { formatTime($0.timestamp) }.joined(separator: ", ")
                parts.append("重点时间点：\(marks)")
            }
            if parts.count > 1 {
                let block = parts.joined(separator: "\n")
                if total + block.count <= maxCharacters {
                    chunks.append(block)
                    total += block.count + 2
                }
            }
        }

        for item in itemsNeedingTranscript {
            guard total < maxCharacters - 300 else { break }
            let transcript = item.fullTranscript
            guard !transcript.isEmpty else { continue }
            let header = "【\(item.title)】(\(dateFmt.string(from: item.createdAt))) 原文节选：\n"
            let remaining = maxCharacters - total - header.count
            let excerpt = transcript.count > remaining
                ? String(transcript.prefix(max(remaining - 30, 100))) + "\n...(后续截断)"
                : transcript
            let block = header + excerpt
            chunks.append(block)
            total += block.count + 2
        }

        return chunks.joined(separator: "\n\n")
    }

    private func loadPersistedMessages() {
        guard let data = UserDefaults.standard.data(forKey: Self.historyStorageKey),
              let saved = try? JSONDecoder().decode([InsightMessage].self, from: data) else {
            return
        }
        messages = saved
    }

    private func persistMessages() {
        let recent = Array(messages.suffix(30))
        if let encoded = try? JSONEncoder().encode(recent) {
            UserDefaults.standard.set(encoded, forKey: Self.historyStorageKey)
        }
    }

    private func askAI() {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }

        let context = buildBoundedContext()
        guard !context.isEmpty else {
            messages.append(InsightMessage(role: .user, content: q))
            messages.append(InsightMessage(role: .assistant, content: "当前筛选范围内没有已转写或已分析的录音记录。"))
            question = ""
            persistMessages()
            return
        }

        let priorHistory = messages
            .filter {
                !$0.content.hasPrefix("请求失败：")
                    && $0.content != "（已停止生成）"
                    && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            .map { (role: $0.role == .user ? "user" : "assistant", content: $0.content) }
        messages.append(InsightMessage(role: .user, content: q))
        let assistantMsg = InsightMessage(role: .assistant, content: "")
        let assistantID = assistantMsg.id
        messages.append(assistantMsg)
        question = ""
        isLoading = true

        activeTask = Task {
            do {
                let final = try await aiService.streamAskQuestion(
                    q,
                    history: priorHistory,
                    context: context
                ) { delta in
                    if let idx = messages.firstIndex(where: { $0.id == assistantID }) {
                        messages[idx].content += delta
                    }
                }
                if let idx = messages.firstIndex(where: { $0.id == assistantID }),
                   messages[idx].content.isEmpty {
                    messages[idx].content = final
                }
            } catch is CancellationError {
                if let idx = messages.firstIndex(where: { $0.id == assistantID }),
                   messages[idx].content.isEmpty {
                    messages[idx].content = "（已停止生成）"
                }
            } catch {
                if let idx = messages.firstIndex(where: { $0.id == assistantID }) {
                    messages[idx].content = "请求失败：\(error.localizedDescription)"
                }
            }
            isLoading = false
            activeTask = nil
            persistMessages()
        }
    }
}
