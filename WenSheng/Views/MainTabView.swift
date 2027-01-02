import SwiftUI
import SwiftData

struct MainTabView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var recorder: AudioRecorderService
    @EnvironmentObject private var queueManager: TranscriptionQueueManager
    @EnvironmentObject private var modelManager: ModelDownloadManager
    @EnvironmentObject private var aiService: AIService
    @State private var selectedTab = 0
    @State private var showRecorderSheet = false
    @State private var externalImportError: String?

    var body: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $selectedTab) {
                RecordingsListView(showRecorderSheet: $showRecorderSheet)
                    .tabItem { Label("记录", systemImage: "waveform") }
                    .tag(0)

                InsightsView()
                    .tabItem { Label("洞察", systemImage: "sparkles") }
                    .tag(1)

                SettingsView()
                    .tabItem { Label("设置", systemImage: "gearshape") }
                    .tag(2)
            }

            // v2.0 Non-blocking mini transcription bar above TabBar
            if queueManager.isBusy {
                MiniTranscriptionBar()
                    .padding(.horizontal, 12)
                    .padding(.bottom, 56)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .fullScreenCover(isPresented: $showRecorderSheet) {
            RecordingSessionView()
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
