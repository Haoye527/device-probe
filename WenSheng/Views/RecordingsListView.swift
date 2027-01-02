import SwiftUI
import SwiftData
import UniformTypeIdentifiers

/// 「时间线」页面：顶部「时间线 + 回今天」+ 一周日期条，下方展示 AI 智能命名的录音条目并支持独立不截断筛选。
struct RecordingsListView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var recorder: AudioRecorderService
    @EnvironmentObject private var modelManager: ModelDownloadManager
    @EnvironmentObject private var queueManager: TranscriptionQueueManager

    @Query(sort: \RecordingItem.createdAt, order: .reverse) private var allRecordings: [RecordingItem]

    @AppStorage("prefer_clock_time") private var preferClockTime = true
    @AppStorage("group_recordings_by_time") private var groupByTime = true
    @State private var selectedDate = Date()
    @State private var filterBySelectedDate = false
    @State private var searchText = ""
    @State private var selectedScope = "全部"
    @State private var selectedCategoryFilter = "全部分类"
    @State private var showImporter = false
    @State private var importError: String?
    @State private var hasPerformedLaunchRecovery = false

    private struct TimeGroupSection: Identifiable {
        let id: String
        let title: String
        let items: [RecordingItem]
    }

    private var activeRecordings: [RecordingItem] {
        allRecordings.filter { !$0.isDeleted }
    }

    private var activeDayKeys: Set<String> {
        Set(activeRecordings.map { dayKeyString(for: $0.createdAt) })
    }

    private var filteredRecordings: [RecordingItem] {
        let cal = Calendar.current
        return activeRecordings.filter { item in
            if filterBySelectedDate && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard cal.isDate(item.createdAt, inSameDayAs: selectedDate) else { return false }
            }

            switch selectedScope {
            case "仅标星":
                guard item.isStarred else { return false }
            default:
                break
            }

            if selectedCategoryFilter != "全部分类" {
                guard item.category == selectedCategoryFilter else { return false }
            }

            let trimmedSearch = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedSearch.isEmpty { return true }
            return item.matchesSearch(trimmedSearch, titleOnly: selectedScope == "仅标题")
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
                timelineHeader
                WeekDateStrip(selectedDate: $selectedDate, activeDayKeys: activeDayKeys)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                    .onChange(of: selectedDate) { _, _ in
                        filterBySelectedDate = true
                    }
                searchBar
                filterRows
                recordingList
            }
            .background(AppTheme.pageBackground)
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

    private var timelineHeader: some View {
        HStack(alignment: .center, spacing: 10) {
            Text("时间线")
                .font(.system(size: 30, weight: .bold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    selectedDate = Date()
                    filterBySelectedDate = true
                }
            } label: {
                Text("回今天")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Calendar.current.isDateInToday(selectedDate) && filterBySelectedDate ? AppTheme.inkForeground : Color.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        Calendar.current.isDateInToday(selectedDate) && filterBySelectedDate
                        ? AppTheme.ink
                        : AppTheme.cardSurface,
                        in: Capsule()
                    )
                    .overlay(Capsule().stroke(AppTheme.borderSubtle, lineWidth: 0.8))
            }
            .buttonStyle(.plain)

            Spacer(minLength: 8)

            HStack(spacing: 2) {
                Menu {
                    Toggle(isOn: $filterBySelectedDate) {
                        Label("仅看所选日期", systemImage: "calendar.badge.clock")
                    }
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
            .background(AppTheme.cardSurface, in: Capsule())
            .overlay(Capsule().stroke(AppTheme.borderSubtle, lineWidth: 0.8))
            .foregroundStyle(.primary)
        }
        .frame(minHeight: 40)
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 8)
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            TextField(
                selectedScope == "仅标题" ? "仅搜索标题关键词..." : "搜索标题、原话或说话人...",
                text: $searchText
            )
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
        .background(AppTheme.cardSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }

    /// 拆分为「范围 + 日期开关」与「可横滑分类胶囊」两行，彻底避免右侧选项被截断。
    private var filterRows: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(RecordingCategory.scopeChips, id: \.self) { scope in
                        let selected = selectedScope == scope
                        Button {
                            selectedScope = scope
                        } label: {
                            Text(scope)
                                .font(.caption.weight(selected ? .semibold : .regular))
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 5)
                                .background(selected ? AppTheme.ink : AppTheme.cardSurface, in: Capsule())
                                .foregroundStyle(selected ? AppTheme.inkForeground : Color.primary)
                        }
                        .buttonStyle(.plain)
                    }

                    Divider()
                        .frame(height: 14)

                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            filterBySelectedDate.toggle()
                        }
                    } label: {
                        Text(filterBySelectedDate ? "仅看当日" : "全部日期")
                            .font(.caption.weight(.medium))
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(
                                filterBySelectedDate ? AppTheme.accent.opacity(0.14) : AppTheme.cardSurface,
                                in: Capsule()
                            )
                            .foregroundStyle(filterBySelectedDate ? AppTheme.accent : Color.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(RecordingCategory.categoryChips, id: \.self) { chip in
                        let selected = selectedCategoryFilter == chip
                        Button {
                            selectedCategoryFilter = chip
                        } label: {
                            Text(chip)
                                .font(.caption.weight(selected ? .semibold : .regular))
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 5)
                                .background(
                                    selected ? AppTheme.accent : AppTheme.cardSurface,
                                    in: Capsule()
                                )
                                .foregroundStyle(selected ? Color.white : Color.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private var recordingList: some View {
        List {
            if groupedSections.isEmpty {
                if activeRecordings.isEmpty {
                    ContentUnavailableView(
                        "还没有语音记录",
                        systemImage: "waveform",
                        description: Text("前往「录音」标签开始录制，或点击右上角导入音频文件")
                    )
                    .listRowBackground(Color.clear)
                } else {
                    VStack(spacing: 10) {
                        ContentUnavailableView(
                            filterBySelectedDate ? "当天暂无录音" : "当前筛选下暂无记录",
                            systemImage: "magnifyingglass",
                            description: Text(filterBySelectedDate ? "点击下方按钮可切回查看全部历史日期" : "可切换上方范围/分类胶囊或清空搜索词")
                        )
                        if filterBySelectedDate {
                            Button("查看全部日期") {
                                withAnimation(.easeInOut(duration: 0.15)) {
                                    filterBySelectedDate = false
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(AppTheme.ink)
                            .controlSize(.small)
                        }
                    }
                    .listRowBackground(Color.clear)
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

                // 底部留白，避免最后几条记录被底部 TabBar / 悬浮 HUD 遮挡
                Color.clear
                    .frame(height: queueManager.hasBottomHUD ? 148 : 84)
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
            .tint(AppTheme.accent)
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                softDeleteRecording(item)
            } label: {
                Label("移至最近删除", systemImage: "trash")
            }
        }
        .contextMenu {
            if item.hasValidTranscript {
                Button {
                    UIPasteboard.general.string = item.fullTranscript
                } label: {
                    Label("复制全文", systemImage: "doc.on.doc")
                }
            }
            if item.transcriptionStatus == .failed {
                Button {
                    queueManager.enqueue(item: item, modelManager: modelManager)
                } label: {
                    Label("重新转写", systemImage: "arrow.clockwise")
                }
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
                softDeleteRecording(item)
            } label: {
                Label("移至最近删除", systemImage: "trash")
            }
        }
    }

    private func softDeleteRecording(_ item: RecordingItem) {
        item.isDeleted = true
        item.deletedAt = Date()
        try? modelContext.save()
    }

    private func recoverInterruptedWork() async {
        // 1. 恢复断点：将因强退中断的千问长音频任务重新加入轮询
        for item in activeRecordings where !item.activeQwenTaskID.isEmpty {
            queueManager.enqueue(item: item, modelManager: modelManager)
        }

        // 2. 扫描孤儿录音文件（包含已软删除的已知文件名，避免误把回收站里的文件当孤儿恢复）
        let knownNames = Set(allRecordings.compactMap { $0.audioFileName })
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

    private var previewDisplayText: String {
        switch item.transcriptionStatus {
        case .failed:
            return item.transcriptionError.isEmpty ? "转写失败，点进详情重试或更换引擎" : "转写失败：\(item.transcriptionError)"
        case .transcribing:
            return "正在后台转写中..."
        case .pending:
            return item.previewSnippet.isEmpty ? "等待转写..." : item.previewSnippet
        case .completed:
            return item.previewSnippet.isEmpty ? (item.segments.first?.text ?? "暂无文字内容") : item.previewSnippet
        }
    }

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
                        .foregroundStyle(AppTheme.ink)
                }
                Text(formatTime(item.duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Text(previewDisplayText)
                .font(.subheadline)
                .foregroundStyle(item.transcriptionStatus == .failed ? AppTheme.danger : Color.secondary)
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
                        .background(AppTheme.accent.opacity(0.12), in: Capsule())
                        .foregroundStyle(AppTheme.accent)
                }
                Text("·")
                Text(item.languageCode == "auto" ? "自动识别" : OfflineModelID.languageName(forCode: item.languageCode))
                if item.transcriptionDurationSeconds > 0 {
                    Text("·")
                    Text("转写 \(formatTime(item.transcriptionDurationSeconds))")
                }
                if !item.bookmarks.isEmpty {
                    Label("\(item.bookmarks.count)", systemImage: "bookmark.fill")
                        .foregroundStyle(AppTheme.accent)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .padding(.vertical, 4)
    }
}
