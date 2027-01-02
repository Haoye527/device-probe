import SwiftUI
import SwiftData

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

    @EnvironmentObject private var aiService: AIService
    @Query(sort: \RecordingItem.createdAt, order: .reverse) private var recordings: [RecordingItem]

    @State private var scope = 0 // 0: 今天, 1: 近 7 天, 2: 仅看标星
    @State private var question = ""
    @State private var messages: [InsightMessage] = []
    @State private var isLoading = false
    @State private var activeTask: Task<Void, Never>?

    private static let historyStorageKey = "insights_chat_history_v1"

    private let quickPrompts = [
        "总结今天的核心结论与高频词",
        "提取本周所有未完成的承诺与待办",
        "整理最近标星录音中的关键决策"
    ]

    private var scopedRecordings: [RecordingItem] {
        let now = Date()
        switch scope {
        case 0:
            return recordings.filter { Calendar.current.isDateInToday($0.createdAt) }
        case 1:
            let weekAgo = Calendar.current.date(byAdding: .day, value: -7, to: now) ?? now
            return recordings.filter { $0.createdAt >= weekAgo }
        default:
            return recordings.filter { $0.isStarred }
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Picker("范围", selection: $scope) {
                    Text("今天").tag(0)
                    Text("近 7 天").tag(1)
                    Text("仅看标星").tag(2)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(quickPrompts, id: \.self) { chip in
                            Button(chip) {
                                question = chip
                                askAI()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isLoading)
                        }
                    }
                    .padding(.horizontal)
                }

                ScrollViewReader { proxy in
                    ScrollView {
                        if messages.isEmpty {
                            ContentUnavailableView(
                                "向你的语音记忆库提问",
                                systemImage: "sparkles",
                                description: Text("当前范围包含 \(scopedRecordings.count) 条录音记录，优先检索 AI 摘要覆盖更多历史记录")
                            )
                            .padding(.top, 36)
                        } else {
                            LazyVStack(alignment: .leading, spacing: 12) {
                                ForEach(messages) { msg in
                                    messageBubble(msg)
                                }
                                Color.clear.frame(height: 1).id("insights_bottom")
                            }
                            .padding(.horizontal)
                        }
                    }
                    .onChange(of: messages) { _, _ in
                        withAnimation(.easeOut(duration: 0.15)) {
                            proxy.scrollTo("insights_bottom", anchor: .bottom)
                        }
                    }
                }

                HStack(spacing: 8) {
                    TextField("问问闻声 AI（支持多轮追问）...", text: $question)
                        .textFieldStyle(.roundedBorder)
                        .submitLabel(.send)
                        .onSubmit {
                            if !isLoading { askAI() }
                        }

                    if isLoading {
                        Button {
                            activeTask?.cancel()
                            activeTask = nil
                            isLoading = false
                            persistMessages()
                        } label: {
                            Image(systemName: "stop.circle.fill")
                                .font(.title2)
                                .foregroundStyle(.red)
                        }
                    } else {
                        Button {
                            askAI()
                        } label: {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.title2)
                        }
                        .disabled(question.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                .padding(.horizontal)
                .padding(.bottom, 72)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("洞察")
            .onAppear {
                if messages.isEmpty {
                    loadPersistedMessages()
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if !messages.isEmpty {
                        Button("清空") {
                            activeTask?.cancel()
                            activeTask = nil
                            isLoading = false
                            messages = []
                            persistMessages()
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func messageBubble(_ msg: InsightMessage) -> some View {
        HStack {
            if msg.role == .user { Spacer(minLength: 36) }
            VStack(alignment: .leading, spacing: 4) {
                if msg.role == .assistant && msg.content.isEmpty && isLoading {
                    ProgressView("正在思考...")
                        .controlSize(.small)
                } else if msg.role == .assistant {
                    Text.markdown(msg.content)
                        .font(.body)
                        .textSelection(.enabled)
                } else {
                    Text(msg.content)
                        .font(.body)
                }
            }
            .padding(12)
            .background(
                msg.role == .user ? Color.accentColor.opacity(0.16) : Color(.secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 14)
            )
            if msg.role == .assistant { Spacer(minLength: 16) }
        }
    }

    /// 摘要优先上下文构建：
    /// 先打包所有录音的 AI 摘要与重点标记（可覆盖几十条 2 小时录音），剩余预算再补充无摘要录音的逐字稿节选。
    private func buildBoundedContext(maxCharacters: Int = 32_000) -> String {
        let validItems = scopedRecordings.filter { !$0.segments.isEmpty || !$0.analyses.isEmpty }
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

        // 用剩余上下文额度补充尚未生成 AI 摘要的原始逐字稿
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

        let priorHistory = messages.map { (role: $0.role == .user ? "user" : "assistant", content: $0.content) }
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
