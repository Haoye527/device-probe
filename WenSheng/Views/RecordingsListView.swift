import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct RecordingsListView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var recorder: AudioRecorderService
    @EnvironmentObject private var modelManager: ModelDownloadManager
    @EnvironmentObject private var queueManager: TranscriptionQueueManager

    @Query(sort: \RecordingItem.createdAt, order: .reverse) private var recordings: [RecordingItem]

    @AppStorage("prefer_clock_time") private var preferClockTime = true
    @AppStorage("group_recordings_by_time") private var groupByTime = true
    @State private var searchText = ""
    @State private var selectedCategoryFilter = "全部"
    @State private var showImporter = false
    @State private var importError: String?
    @State private var hasPerformedLaunchRecovery = false

    private struct TimeGroupSection: Identifiable {
        let id: String
        let title: String
        let items: [RecordingItem]
    }

    private var filteredRecordings: [RecordingItem] {
        recordings.filter { item in
            let categoryOK: Bool
            switch selectedCategoryFilter {
            case "全部":
                categoryOK = true
            case "仅标星":
                categoryOK = item.isStarred
            default:
                categoryOK = item.category == selectedCategoryFilter
            }
            guard categoryOK else { return false }
            return searchText.isEmpty || item.matchesSearch(searchText)
        }
    }

    private static let monthFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy年MM月"
        return f
    }()

    private var groupedSections: [TimeGroupSection] {
        let items = filteredRecordings
        guard groupByTime else {
            return items.isEmpty ? [] : [TimeGroupSection(id: "all", title: "全部录音", items: items)]
        }

        let cal = Calendar.current
        let weekAgo = cal.date(byAdding: .day, value: -7, to: Date())

        var buckets: [(id: String, title: String, items: [RecordingItem])] = []
        var bucketIndex: [String: Int] = [:]

        for item in items {
            let key: String
            let title: String
            if cal.isDateInToday(item.createdAt) {
                key = "today"
                title = "今天"
            } else if cal.isDateInYesterday(item.createdAt) {
                key = "yesterday"
                title = "昨天"
            } else if let weekAgo, item.createdAt >= weekAgo {
                key = "week"
                title = "近 7 天"
            } else {
                let ym = Self.monthFormatter.string(from: item.createdAt)
                key = ym
                title = ym
            }
            if let idx = bucketIndex[key] {
                buckets[idx].items.append(item)
            } else {
                bucketIndex[key] = buckets.count
                buckets.append((id: key, title: title, items: [item]))
            }
        }
        return buckets.map { TimeGroupSection(id: $0.id, title: $0.title, items: $0.items) }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                PrimaryTabHeader(title: "闻声") {
                    HStack(spacing: 2) {
                        Menu {
                            Toggle(isOn: $groupByTime) {
                                Label("按时间分组", systemImage: "calendar")
                            }
                            Toggle(isOn: $preferClockTime) {
                                Label("显示真实录制时刻", systemImage: "clock")
                            }
                        } label: {
                            Image(systemName: "line.3.horizontal.decrease.circle")
                                .font(.body.weight(.medium))
                                .frame(width: 36, height: 34)
                                .contentShape(Rectangle())
                        }

                        Divider()
                            .frame(height: 18)

                        Button {
                            showImporter = true
                        } label: {
                            Image(systemName: "square.and.arrow.down")
                                .font(.body.weight(.medium))
                                .frame(width: 36, height: 34)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("导入音频")
                    }
                    .padding(.horizontal, 4)
                    .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                    .overlay(Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 0.8))
                    .foregroundStyle(.primary)
                }
                searchBar
                categoryFilterBar
                recordingList
            }
            .background(Color(.systemGroupedBackground))
            .toolbar(.hidden, for: .navigationBar)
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

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            TextField("搜索标题、原话或说话人...", text: $searchText)
                .font(.subheadline)
                .submitLabel(.search)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
    }

    private var categoryFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(RecordingCategory.filterChips, id: \.self) { chip in
                    let selected = selectedCategoryFilter == chip
                    Button {
                        selectedCategoryFilter = chip
                    } label: {
                        Text(chip)
                            .font(.caption.weight(selected ? .semibold : .regular))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                selected ? Color.accentColor : Color(.secondarySystemGroupedBackground),
                                in: Capsule()
                            )
                            .foregroundStyle(selected ? Color.white : Color.primary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private var recordingList: some View {
        List {
            if !recordings.isEmpty {
                Section {
                    RecordingStatsCard(recordings: recordings)
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                        .listRowBackground(Color.clear)
                }
            }

            if groupedSections.isEmpty {
                if recordings.isEmpty {
                    ContentUnavailableView(
                        "还没有语音记录",
                        systemImage: "waveform",
                        description: Text("点击底部「录音」标签开始录制，或右上角导入音频文件")
                    )
                } else {
                    ContentUnavailableView(
                        "当前筛选下暂无记录",
                        systemImage: "magnifyingglass",
                        description: Text("可切换上方分类胶囊或清空搜索关键词")
                    )
                }
            } else {
                ForEach(groupedSections) { section in
                    Section {
                        ForEach(section.items) { item in
                            recordingRow(for: item)
                        }
                    } header: {
                        if groupByTime {
                            Text("\(section.title) · \(section.items.count) 条")
                        }
                    }
                }

                // 底部留白，避免最后几条记录被底部悬浮 TabBar / 后台转写条遮挡
                Color.clear
                    .frame(height: queueManager.isBusy ? 148 : 84)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.insetGrouped)
        .contentMargins(.top, 4, for: .scrollContent)
    }

    @ViewBuilder
    private func recordingRow(for item: RecordingItem) -> some View {
        let starTitle = item.isStarred ? "取消标星" : "标星"
        let starIcon = item.isStarred ? "star.slash" : "star.fill"
        let contextStarTitle = item.isStarred ? "取消标星" : "标星重点"

        NavigationLink(destination: RecordingDetailView(recording: item)) {
            RecordingRowCard(item: item, preferClockTime: preferClockTime)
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
            Menu {
                ForEach(RecordingCategory.presets, id: \.self) { cat in
                    Button {
                        item.category = cat
                        try? modelContext.save()
                    } label: {
                        Label(cat, systemImage: item.category == cat ? "checkmark" : "folder")
                    }
                }
            } label: {
                Label("设置分类", systemImage: "folder")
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
    let preferClockTime: Bool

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

            HStack(spacing: 6) {
                if preferClockTime {
                    Text(formatClockRange(start: item.createdAt, duration: item.duration))
                        .monospacedDigit()
                } else {
                    Text(item.createdAt, style: .date)
                }
                if !item.category.isEmpty, item.category != "未分类" {
                    Text(item.category)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
                Text("·")
                Text(item.languageCode == "auto" ? "自动识别" : OfflineModelID.languageName(forCode: item.languageCode))
                if item.transcriptionDurationSeconds > 0 {
                    Text("·")
                    Text("转写 \(formatTime(item.transcriptionDurationSeconds))")
                }
                if !item.bookmarks.isEmpty {
                    Label("\(item.bookmarks.count)", systemImage: "bookmark.fill")
                        .foregroundStyle(.orange)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .padding(.vertical, 4)
    }
}
