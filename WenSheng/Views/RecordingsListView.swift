import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct RecordingsListView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var recorder: AudioRecorderService
    @EnvironmentObject private var modelManager: ModelDownloadManager
    @EnvironmentObject private var queueManager: TranscriptionQueueManager

    @Query(sort: \RecordingItem.createdAt, order: .reverse) private var recordings: [RecordingItem]
    @Binding var showRecorderSheet: Bool

    @State private var searchText = ""
    @State private var showImporter = false
    @State private var importError: String?
    @State private var hasPerformedLaunchRecovery = false

    private var filteredRecordings: [RecordingItem] {
        guard !searchText.isEmpty else { return recordings }
        return recordings.filter { $0.matchesSearch(searchText) }
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottomTrailing) {
                recordingList
                floatingRecordButton
            }
            .navigationTitle("闻声")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showImporter = true
                    } label: {
                        Label("导入", systemImage: "square.and.arrow.down")
                    }
                }
            }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.audio, .mpeg4Audio, .mp3, .wav, .aiff, .movie],
                allowsMultipleSelection: false,
                onCompletion: handleImportResult
            )
            .alert("导入失败", isPresented: Binding(
                get: { importError != nil },
                set: { if !$0 { importError = nil } }
            )) {
                Button("确定", role: .cancel) { importError = nil }
            } message: {
                Text(importError ?? "")
            }
            .task {
                guard !hasPerformedLaunchRecovery else { return }
                hasPerformedLaunchRecovery = true
                await recoverInterruptedWork()
            }
        }
    }

    @ViewBuilder
    private var recordingList: some View {
        List {
            if filteredRecordings.isEmpty {
                ContentUnavailableView(
                    "还没有语音记录",
                    systemImage: "waveform",
                    description: Text("点击右下角「开始录音」或右上角导入音频文件")
                )
            } else {
                ForEach(filteredRecordings) { item in
                    recordingRow(for: item)
                }

                // 底部留白，避免最后几条记录被「开始录音」悬浮按钮与底部导航栏遮挡
                Color.clear
                    .frame(height: queueManager.isBusy ? 148 : 96)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $searchText, prompt: "搜索标题或原话...")
    }

    @ViewBuilder
    private func recordingRow(for item: RecordingItem) -> some View {
        let starTitle = item.isStarred ? "取消标星" : "标星"
        let starIcon = item.isStarred ? "star.slash" : "star.fill"
        let contextStarTitle = item.isStarred ? "取消标星" : "标星重点"

        NavigationLink(destination: RecordingDetailView(recording: item)) {
            RecordingRowCard(item: item)
        }
        .swipeActions(edge: .leading) {
            Button {
                item.isStarred.toggle()
                try? modelContext.save()
            } label: {
                Label(starTitle, systemImage: starIcon)
            }
            .tint(.yellow)
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                deleteRecording(item)
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
        .contextMenu {
            Button {
                UIPasteboard.general.string = item.fullTranscript
            } label: {
                Label("复制全文", systemImage: "doc.on.doc")
            }
            Button {
                item.isStarred.toggle()
                try? modelContext.save()
            } label: {
                Label(contextStarTitle, systemImage: "star")
            }
            Button(role: .destructive) {
                deleteRecording(item)
            } label: {
                Label("删除记录", systemImage: "trash")
            }
        }
    }

    private func deleteRecording(_ item: RecordingItem) {
        if let url = item.audioFileURL {
            try? FileManager.default.removeItem(at: url)
        }
        modelContext.delete(item)
        try? modelContext.save()
    }

    private func recoverInterruptedWork() async {
        // 1. 恢复断点：将因强退中断的千问长音频任务重新加入轮询，避免重复上传计费
        for item in recordings where !item.activeQwenTaskID.isEmpty {
            queueManager.enqueue(item: item, modelManager: modelManager)
        }

        // 2. 扫描孤儿录音文件（断电/强退导致未及时写入数据库的录音）
        let knownNames = Set(recordings.compactMap { $0.audioFileName })
        let orphans = await recorder.discoverOrphanedAudioFiles(excluding: knownNames)
        guard !orphans.isEmpty else { return }

        let formatter = DateFormatter()
        formatter.dateFormat = "MM月dd日 HH:mm"
        for orphan in orphans {
            let title = "\(formatter.string(from: orphan.createdAt)) 录音（已恢复）"
            let recovered = RecordingItem(
                title: title,
                createdAt: orphan.createdAt,
                duration: orphan.duration,
                audioFileName: orphan.fileName,
                languageCode: "zh-Hans"
            )
            recovered.waveformSamples = orphan.waveform
            recovered.previewSnippet = "已从本地缓存自动恢复，等待转写..."
            modelContext.insert(recovered)
            queueManager.enqueue(item: recovered, modelManager: modelManager)
        }
        try? modelContext.save()
    }

    private var floatingRecordButton: some View {
        Button {
            showRecorderSheet = true
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "mic.fill")
                Text("开始录音")
                    .fontWeight(.semibold)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 13)
            .background(.red.gradient, in: Capsule())
            .foregroundStyle(.white)
            .shadow(color: .red.opacity(0.35), radius: 10, y: 5)
        }
        .padding(.trailing, 20)
        .padding(.bottom, queueManager.isBusy ? 82 : 20)
    }

    private func handleImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            Task {
                do {
                    try await queueManager.importAudioURL(
                        url,
                        recorder: recorder,
                        modelManager: modelManager,
                        modelContext: modelContext
                    )
                } catch {
                    importError = error.localizedDescription
                }
            }
        case .failure(let error):
            importError = error.localizedDescription
        }
    }
}

struct RecordingRowCard: View {
    let item: RecordingItem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(item.title)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                if item.isStarred {
                    Image(systemName: "star.fill")
                        .font(.caption)
                        .foregroundStyle(.yellow)
                }
                Text(formatTime(item.duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Text(item.previewSnippet.isEmpty ? (item.segments.first?.text ?? "等待离线转写...") : item.previewSnippet)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            HStack(spacing: 8) {
                Text(item.createdAt, style: .date)
                Text("·")
                Text(item.languageCode == "auto" ? "自动识别" : OfflineModelID.languageName(forCode: item.languageCode))
                if !item.bookmarks.isEmpty {
                    Label("\(item.bookmarks.count) 处标记", systemImage: "bookmark.fill")
                        .foregroundStyle(.orange)
                }
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
    }
}
