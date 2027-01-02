import SwiftUI
import SwiftData

struct MainTabView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var recorder: AudioRecorderService
    @EnvironmentObject private var queueManager: TranscriptionQueueManager
    @EnvironmentObject private var modelManager: ModelDownloadManager
    @EnvironmentObject private var aiService: AIService
    @State private var selectedTab = 0
    @State private var externalImportError: String?

    var body: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $selectedTab) {
                RecordingsListView()
                    .tabItem { Label("记录", systemImage: "list.bullet.rectangle") }
                    .tag(0)

                RecordingSessionView(onRecordingCompleted: {
                    selectedTab = 0
                })
                .tabItem { Label("录音", systemImage: "mic.fill") }
                .tag(1)

                InsightsView()
                    .tabItem { Label("洞察", systemImage: "sparkles") }
                    .tag(2)

                SettingsView()
                    .tabItem { Label("设置", systemImage: "gearshape") }
                    .tag(3)
            }

            // v2.0 Non-blocking mini transcription bar above TabBar
            if queueManager.isBusy {
                MiniTranscriptionBar()
                    .padding(.horizontal, 12)
                    .padding(.bottom, 56)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onAppear {
            queueManager.aiService = aiService
        }
        .onOpenURL { url in
            selectedTab = 0
            Task {
                do {
                    try await queueManager.importAudioURL(
                        url,
                        recorder: recorder,
                        modelManager: modelManager,
                        modelContext: modelContext
                    )
                } catch {
                    externalImportError = error.localizedDescription
                }
            }
        }
        .alert("分享导入失败", isPresented: Binding(
            get: { externalImportError != nil },
            set: { if !$0 { externalImportError = nil } }
        )) {
            Button("确定", role: .cancel) { externalImportError = nil }
        } message: {
            Text(externalImportError ?? "")
        }
    }
}

struct MiniTranscriptionBar: View {
    @EnvironmentObject private var queueManager: TranscriptionQueueManager
    @EnvironmentObject private var modelManager: ModelDownloadManager

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: queueManager.missingModel != nil ? "arrow.down.circle.fill" : "waveform.circle.fill")
                .font(.title2)
                .foregroundStyle(queueManager.missingModel != nil ? .orange : .blue)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(queueManager.activeTitle ?? "正在转写")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if queueManager.queuedCount > 0 {
                        Text("+\(queueManager.queuedCount)")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.2), in: Capsule())
                    }
                }
                if let missing = queueManager.missingModel {
                    Text("缺少 \(missing.title)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView(value: queueManager.progress)
                        .tint(.blue)
                }
            }

            Spacer()

            if let missing = queueManager.missingModel {
                Button("下载 \(String(format: "%.0fMB", missing.sizeMB))") {
                    queueManager.downloadMissingAndResume(modelManager: modelManager)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    queueManager.skipCurrentMissing(modelManager: modelManager)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            } else {
                Text("\(Int(queueManager.progress * 100))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 4)
    }
}

extension Text {
    static func markdown(_ source: String) -> Text {
        if let attr = try? AttributedString(
            markdown: source,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attr)
        }
        return Text(source)
    }
}

/// 统一的主 Tab 顶部紧凑标题栏：大标题与右侧按钮同一水平基线，避免系统导航栏顶部多余留白。
struct PrimaryTabHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder let trailing: () -> Trailing

    init(title: String, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.title = title
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(title)
                .font(.system(size: 30, weight: .bold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 8)
            trailing()
        }
        .frame(minHeight: 40)
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 8)
    }
}

extension PrimaryTabHeader where Trailing == EmptyView {
    init(title: String) {
        self.init(title: title) { EmptyView() }
    }
}

/// 轻量级 Markdown 块渲染视图：支持标题（# / ## / ###）、引用块（>）、列表项与行内加粗/代码。
struct MarkdownBlockView: View {
    let source: String

    private enum Block {
        case heading(level: Int, text: String)
        case quote(String)
        case bullet(String)
        case paragraph(String)
    }

    private var blocks: [Block] {
        var result: [Block] = []
        var paragraphLines: [String] = []

        func flushParagraph() {
            guard !paragraphLines.isEmpty else { return }
            result.append(.paragraph(paragraphLines.joined(separator: "\n")))
            paragraphLines.removeAll(keepingCapacity: true)
        }

        for rawLine in source.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flushParagraph()
                continue
            }
            if trimmed.hasPrefix("### ") {
                flushParagraph()
                result.append(.heading(level: 3, text: String(trimmed.dropFirst(4))))
            } else if trimmed.hasPrefix("## ") {
                flushParagraph()
                result.append(.heading(level: 2, text: String(trimmed.dropFirst(3))))
            } else if trimmed.hasPrefix("# ") {
                flushParagraph()
                result.append(.heading(level: 1, text: String(trimmed.dropFirst(2))))
            } else if trimmed.hasPrefix(">") {
                flushParagraph()
                let quoteBody = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
                result.append(.quote(quoteBody))
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                flushParagraph()
                result.append(.bullet(String(trimmed.dropFirst(2))))
            } else {
                paragraphLines.append(rawLine)
            }
        }
        flushParagraph()
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let level, let text):
                    Text.markdown(text)
                        .font(level == 1 ? .title3.bold() : (level == 2 ? .headline : .subheadline.weight(.semibold)))
                        .padding(.top, level == 1 ? 2 : 4)
                case .quote(let text):
                    HStack(alignment: .top, spacing: 8) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.accentColor.opacity(0.65))
                            .frame(width: 3)
                        Text.markdown(text)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                case .bullet(let text):
                    HStack(alignment: .top, spacing: 6) {
                        Text("•")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                        Text.markdown(text)
                            .font(.body)
                    }
                case .paragraph(let text):
                    Text.markdown(text)
                        .font(.body)
                }
            }
        }
        .textSelection(.enabled)
    }
}
