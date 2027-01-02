import SwiftUI
import AVFoundation
import EventKit

struct RecordingDetailView: View {
    // AudioPlayerService 是 @MainActor 类，holder 也须 MainActor 隔离，
    // 否则在非隔离上下文调用其 init() 会报编译错误。
    // 用 @State 持有 holder（而非 @StateObject）是刻意的：
    // 避免 currentTime 高频发布导致整个详情页反复重绘。
    @MainActor
    private final class PlayerHolder {
        let player = AudioPlayerService()
    }

    @Bindable var recording: RecordingItem
    var initialSeekTime: TimeInterval? = nil
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var aiService: AIService
    @EnvironmentObject private var modelManager: ModelDownloadManager
    @EnvironmentObject private var queueManager: TranscriptionQueueManager

    @State private var selectedSection = 1
    @AppStorage("prefer_clock_time") private var preferClockTime = true
    @State private var selectedTemplate: AnalysisTemplate = .meeting
    @State private var isAnalyzing = false
    @State private var streamingMarkdown = ""
    @State private var analysisTask: Task<Void, Never>?
    @State private var aiError: String?
    @State private var editingSegmentID: UUID?
    @State private var inlineEditText = ""
    @FocusState private var focusedSegmentID: UUID?
    @State private var copiedTranscriptTip = false

    @State private var showRenameAlert = false
    @State private var renameBuffer = ""
    @State private var hasAppliedInitialSeek = false
    @State private var showAddTodoAlert = false
    @State private var newTodoTitle = ""
    @State private var remindersStatus: String?
    @State private var isSyncingReminders = false
    @State private var isCorrectingTranscript = false
    @State private var correctionStatus: String?
    @State private var showTranscriptSearch = false
    @State private var transcriptSearchQuery = ""
    @State private var matchedSegmentIDs: [UUID] = []
    @State private var matchedSegmentSet: Set<UUID> = []
    @State private var currentMatchIndex = 0

    @State private var playerHolder = PlayerHolder()
    @State private var cachedSegments: [TranscriptSegment] = []
    @State private var bookmarkedSegmentIDs: Set<UUID> = []
    @State private var sortedBookmarks: [BookmarkMarker] = []
    @State private var cachedExportMarkdown = ""
    @State private var activeSegmentID: UUID?
    @State private var scrollTargetID: UUID?

    private var player: AudioPlayerService { playerHolder.player }

    private var audioExists: Bool {
        guard let url = recording.audioFileURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    var body: some View {
        detailContentWithLifecycle
            .alert("重命名录音", isPresented: $showRenameAlert) {
                TextField("输入标题", text: $renameBuffer)
                Button("保存") {
                    let clean = renameBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty {
                        recording.title = clean
                        recording.isManualTitle = true
                        try? recording.modelContext?.save()
                        rebuildExportCache()
                    }
                }
                Button("取消", role: .cancel) {}
            }
            .alert("添加待办事项", isPresented: $showAddTodoAlert) {
                TextField("输入待办内容", text: $newTodoTitle)
                Button("添加") {
                    let clean = newTodoTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty {
                        recording.todos.append(ActionItem(title: clean))
                        try? recording.modelContext?.save()
                    }
                    newTodoTitle = ""
                }
                Button("取消", role: .cancel) { newTodoTitle = "" }
            }
    }

    private var detailContentWithLifecycle: some View {
        detailBodyStack
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color(.systemGroupedBackground))
            .navigationTitle(recording.title)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(true)
            .toolbar(.hidden, for: .tabBar)
            .toolbar { detailToolbar }
            .onAppear {
                if audioExists, recording.isAudioCleaned {
                    recording.isAudioCleaned = false
                }
                if recording.previewSnippet.isEmpty, !recording.segments.isEmpty {
                    recording.refreshPreviewSnippet()
                }
                player.load(url: audioExists ? recording.audioFileURL : nil, title: recording.title)
                rebuildCachedData()
                extractWaveformIfMissing()
                if !hasAppliedInitialSeek, let seek = initialSeekTime {
                    hasAppliedInitialSeek = true
                    let clamped = min(max(seek, 0), max(recording.duration, 0))
                    if audioExists {
                        player.seek(to: clamped)
                    }
                    if let match = cachedSegments.first(where: { $0.endTime >= clamped }) ?? cachedSegments.last {
                        activeSegmentID = match.id
                        scrollTargetID = match.id
                    }
                }
            }
            .onChange(of: recording.segments.count) { _, _ in
                rebuildCachedData()
            }
            .onChange(of: recording.audioFileName) { _, _ in
                let resumeTime = player.currentTime
                let wasPlaying = player.isPlaying
                player.load(url: audioExists ? recording.audioFileURL : nil, title: recording.title)
                if resumeTime > 0 {
                    if wasPlaying {
                        player.play(from: resumeTime)
                    } else {
                        player.seek(to: resumeTime)
                    }
                }
            }
            .onChange(of: recording.analyses.count) { _, _ in
                rebuildExportCache()
            }
            .onChange(of: transcriptSearchQuery) { _, newQuery in
                updateTranscriptMatches(query: newQuery)
            }
            .onReceive(player.$activeSegmentID.removeDuplicates()) { newID in
                activeSegmentID = newID
            }
            .onDisappear {
                analysisTask?.cancel()
                player.stop()
            }
    }

    private var detailBodyStack: some View {
        VStack(spacing: 8) {
            CompactPlayerHeaderView(
                player: player,
                audioExists: audioExists,
                isAudioCleaned: recording.isAudioCleaned,
                fallbackDuration: recording.duration,
                baseDate: recording.createdAt,
                waveformSamples: recording.waveformSamples,
                bookmarkTimestamps: sortedBookmarks.map { $0.timestamp },
                preferClockTime: $preferClockTime,
                onSeekAndSync: { targetTime in
                    if audioExists {
                        player.seek(to: targetTime)
                    }
                    if let targetID = segmentID(near: targetTime) {
                        activeSegmentID = targetID
                        scrollTargetID = targetID
                    }
                }
            )

            if !sortedBookmarks.isEmpty {
                bookmarksStrip
            }

            if recording.transcriptionStatus == .failed {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(AppTheme.danger)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("转写失败")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(AppTheme.danger)
                        if !recording.transcriptionError.isEmpty {
                            Text(recording.transcriptionError)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if audioExists {
                            HStack(spacing: 8) {
                                Button("重试") {
                                    retranscribe(languageCode: recording.languageCode, engine: nil)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(AppTheme.ink)
                                .controlSize(.mini)

                                Menu("换引擎重转") {
                                    ForEach(ASREngineType.allCases) { eng in
                                        Button(eng.rawValue) {
                                            retranscribe(languageCode: recording.languageCode, engine: eng)
                                        }
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                            .padding(.top, 2)
                        }
                    }
                    Spacer()
                }
                .padding(10)
                .background(AppTheme.danger.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
            }

            if recording.transcriptEdited {
                HStack {
                    Text("逐字稿已修订，建议重新生成 AI 摘要")
                        .font(.caption)
                    Spacer()
                    Button("重新分析") { runAIAnalysis() }
                        .buttonStyle(.borderedProminent)
                        .tint(AppTheme.ink)
                        .controlSize(.mini)
                }
                .padding(8)
                .background(AppTheme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
            }

            Picker("视图", selection: $selectedSection) {
                Text("AI 摘要").tag(0)
                Text("逐字稿").tag(1)
                Text("待办 (\(recording.todos.count))").tag(2)
            }
            .pickerStyle(.segmented)

            if selectedSection == 0 {
                ScrollView {
                    aiSummarySection
                        .padding(.bottom, 20)
                }
            } else if selectedSection == 1 {
                transcriptWaterfallView
            } else {
                ScrollView {
                    todoSection
                        .padding(.bottom, 20)
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var detailToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button {
                dismiss()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.subheadline.weight(.bold))
                    Text("返回")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(AppTheme.cardSurface, in: Capsule())
                .overlay(Capsule().stroke(AppTheme.borderSubtle, lineWidth: 0.8))
            }
            .buttonStyle(.plain)
        }

        ToolbarItemGroup(placement: .topBarTrailing) {
            Button {
                recording.isStarred.toggle()
                try? recording.modelContext?.save()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: recording.isStarred ? "star.fill" : "star")
                    Text(recording.isStarred ? "已星" : "标星")
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(recording.isStarred ? AppTheme.accent : Color.primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(AppTheme.cardSurface, in: Capsule())
                .overlay(Capsule().stroke(AppTheme.borderSubtle, lineWidth: 0.8))
            }
            .buttonStyle(.plain)

            Menu {
                Button {
                    renameBuffer = recording.title
                    showRenameAlert = true
                } label: {
                    Label("重命名", systemImage: "pencil")
                }

                if !cachedSegments.isEmpty {
                    Button {
                        generateAITitle()
                    } label: {
                        Label("AI 智能起名", systemImage: "sparkles")
                    }
                }

                Menu {
                    ForEach(RecordingCategory.presets, id: \.self) { cat in
                        Button {
                            recording.category = cat
                            try? recording.modelContext?.save()
                        } label: {
                            Label(cat, systemImage: recording.category == cat ? "checkmark" : "folder")
                        }
                    }
                } label: {
                    Label("分类（\(recording.category)）", systemImage: "folder")
                }

                Button {
                    preferClockTime.toggle()
                } label: {
                    Label(preferClockTime ? "切为相对时长" : "切为真实时刻", systemImage: "clock")
                }

                Divider()

                ShareLink(item: cachedExportMarkdown, subject: Text(recording.title)) {
                    Label("分享全文与摘要", systemImage: "doc.text")
                }

                if let audioURL = recording.audioFileURL, audioExists {
                    ShareLink(item: audioURL) {
                        Label("导出原音频", systemImage: "waveform")
                    }
                }

                if audioExists {
                    Divider()
                    Menu {
                        ForEach(ASREngineType.allCases) { eng in
                            Button(eng.rawValue) {
                                retranscribe(languageCode: recording.languageCode, engine: eng)
                            }
                        }
                    } label: {
                        Label("更换引擎重新转写", systemImage: "waveform.badge.magnifyingglass")
                    }

                    Menu {
                        Button("自动识别（TinyLID）") {
                            retranscribe(languageCode: "auto", engine: nil)
                        }
                        Divider()
                        ForEach(OfflineModelID.allLanguages) { lang in
                            Button("\(lang.name)（\(lang.code)）") {
                                retranscribe(languageCode: lang.code, engine: nil)
                            }
                        }
                    } label: {
                        Label("切换语种重新转写", systemImage: "arrow.clockwise")
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "ellipsis.circle")
                    Text("更多")
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(AppTheme.cardSurface, in: Capsule())
                .overlay(Capsule().stroke(AppTheme.borderSubtle, lineWidth: 0.8))
            }
        }
    }

    private func extractWaveformIfMissing() {
        guard recording.waveformSamples.isEmpty,
              let url = recording.audioFileURL,
              audioExists else { return }
        Task {
            let extracted = await Task.detached(priority: .utility) {
                TinyASRBridge.extractWaveformPreview(url: url, targetPoints: 400)
            }.value
            if !extracted.isEmpty {
                recording.waveformSamples = extracted
                try? recording.modelContext?.save()
            }
        }
    }

    private func rebuildCachedData() {
        let sorted = recording.segments.sorted { $0.startTime < $1.startTime }
        let bookmarks = recording.bookmarks.sorted { $0.timestamp < $1.timestamp }
        var markedIDs = Set<UUID>()
        if !bookmarks.isEmpty {
            for seg in sorted {
                let segEnd = max(seg.endTime, seg.startTime)
                if bookmarks.contains(where: { $0.timestamp >= seg.startTime - 1.0 && $0.timestamp <= segEnd + 1.0 }) {
                    markedIDs.insert(seg.id)
                }
            }
        }
        cachedSegments = sorted
        sortedBookmarks = bookmarks
        bookmarkedSegmentIDs = markedIDs
        player.configureTranscriptData(sortedSegments: sorted, fallbackDuration: recording.duration)
        rebuildExportCache()
    }

    private func rebuildExportCache() {
        var parts = ["# \(recording.title)", ""]
        if !recording.analyses.isEmpty {
            for record in recording.analyses {
                parts.append("## \(record.templateRaw)")
                parts.append(record.contentMarkdown)
                parts.append("")
            }
        }
        if !cachedSegments.isEmpty {
            parts.append("## 逐字稿")
            for seg in cachedSegments {
                let spk = seg.speakerLabel.isEmpty ? "" : " [\(seg.speakerLabel)]"
                parts.append("[\(formatTime(seg.startTime))]\(spk) \(seg.text)")
            }
        }
        cachedExportMarkdown = parts.joined(separator: "\n")
        updateTranscriptMatches(query: transcriptSearchQuery)
    }

    private func updateTranscriptMatches(query: String) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            matchedSegmentIDs = []
            matchedSegmentSet = []
            currentMatchIndex = 0
            return
        }
        let ids = cachedSegments
            .filter {
                $0.text.localizedCaseInsensitiveContains(q)
                    || $0.speakerLabel.localizedCaseInsensitiveContains(q)
            }
            .map { $0.id }
        matchedSegmentIDs = ids
        matchedSegmentSet = Set(ids)
        currentMatchIndex = 0
        if let first = ids.first {
            scrollTargetID = first
        }
    }

    private func stepSearchMatch(delta: Int) {
        guard !matchedSegmentIDs.isEmpty else { return }
        let count = matchedSegmentIDs.count
        currentMatchIndex = (currentMatchIndex + delta + count) % count
        scrollTargetID = matchedSegmentIDs[currentMatchIndex]
    }

    private func segmentID(near time: TimeInterval) -> UUID? {
        guard !cachedSegments.isEmpty else { return nil }
        var lo = 0
        var hi = cachedSegments.count - 1
        var best = 0
        while lo <= hi {
            let mid = (lo + hi) >> 1
            if cachedSegments[mid].startTime <= time {
                best = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return cachedSegments[best].id
    }

    // MARK: - 逐字稿时间线瀑布流（左侧时刻与声波逐段对齐右侧文字，支持卡片内直接原位编辑）

    private var transcriptWaterfallView: some View {
        let totalDuration = max(player.duration > 0 ? player.duration : recording.duration, 0.01)
        let firstID = cachedSegments.first?.id
        let lastID = cachedSegments.last?.id

        return VStack(spacing: 10) {
            if !cachedSegments.isEmpty {
                transcriptActionBar
            }

            ScrollViewReader { scrollProxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if cachedSegments.isEmpty {
                            Text("等待离线转写...")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding()
                        } else {
                            ForEach(cachedSegments) { seg in
                                TranscriptWaterfallRow(
                                    segment: seg,
                                    createdAt: recording.createdAt,
                                    totalDuration: totalDuration,
                                    preferClockTime: preferClockTime,
                                    waveformSamples: recording.waveformSamples,
                                    audioExists: audioExists,
                                    isFirst: seg.id == firstID,
                                    isLast: seg.id == lastID,
                                    isCurrent: seg.id == activeSegmentID,
                                    isPlayed: audioExists && seg.endTime <= player.currentTime,
                                    isSearchMatch: matchedSegmentSet.contains(seg.id),
                                    hasBookmark: bookmarkedSegmentIDs.contains(seg.id),
                                    isEditing: editingSegmentID == seg.id,
                                    inlineEditText: $inlineEditText,
                                    focusedSegmentID: $focusedSegmentID,
                                    onTapPlay: {
                                        if audioExists && editingSegmentID == nil {
                                            player.play(from: seg.startTime)
                                        }
                                    },
                                    onStartEdit: {
                                        inlineEditText = seg.text
                                        editingSegmentID = seg.id
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                                            focusedSegmentID = seg.id
                                        }
                                    },
                                    onSaveEdit: {
                                        let cleaned = inlineEditText.trimmingCharacters(in: .whitespacesAndNewlines)
                                        if !cleaned.isEmpty {
                                            seg.text = cleaned
                                            recording.transcriptEdited = true
                                            recording.refreshPreviewSnippet()
                                            try? recording.modelContext?.save()
                                            rebuildExportCache()
                                        }
                                        focusedSegmentID = nil
                                        editingSegmentID = nil
                                    },
                                    onCancelEdit: {
                                        focusedSegmentID = nil
                                        editingSegmentID = nil
                                    }
                                )
                                .id(seg.id)
                            }
                        }
                    }
                    .padding(.top, 4)
                    .padding(.bottom, 16)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: activeSegmentID) { _, newID in
                    guard player.isPlaying, let newID else { return }
                    withAnimation(.easeInOut(duration: 0.25)) {
                        scrollProxy.scrollTo(newID, anchor: .center)
                    }
                }
                .onChange(of: scrollTargetID) { _, newID in
                    guard let newID else { return }
                    withAnimation(.easeInOut(duration: 0.2)) {
                        scrollProxy.scrollTo(newID, anchor: .center)
                    }
                }
            }
            .frame(maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var transcriptActionBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                let langLabel = recording.languageCode == "auto" ? "自动识别" : OfflineModelID.languageName(forCode: recording.languageCode)
                let timingSuffix = recording.transcriptionDurationSeconds > 0
                    ? " · \(formatTime(recording.transcriptionDurationSeconds))"
                    : ""
                Text("\(langLabel) · \(String(cachedSegments.count))段\(timingSuffix)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .layoutPriority(1)
                Spacer(minLength: 4)

                Button {
                    UIPasteboard.general.string = recording.fullTranscript
                    copiedTranscriptTip = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                        copiedTranscriptTip = false
                    }
                } label: {
                    Label(copiedTranscriptTip ? "已复制" : "复制全文", systemImage: copiedTranscriptTip ? "checkmark" : "doc.on.doc")
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)
                .buttonStyle(.bordered)
                .controlSize(.mini)

                if audioExists {
                    Menu {
                        ForEach(ASREngineType.allCases) { eng in
                            Button(eng.rawValue) {
                                retranscribe(languageCode: recording.languageCode, engine: eng)
                            }
                        }
                    } label: {
                        Label("重转", systemImage: "arrow.clockwise")
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        showTranscriptSearch.toggle()
                        if !showTranscriptSearch {
                            transcriptSearchQuery = ""
                        }
                    }
                } label: {
                    Image(systemName: showTranscriptSearch ? "magnifyingglass.circle.fill" : "magnifyingglass")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Button {
                    correctTranscriptWithAI()
                } label: {
                    if isCorrectingTranscript {
                        HStack(spacing: 4) {
                            ProgressView().controlSize(.mini)
                            Text("纠错中")
                                .lineLimit(1)
                        }
                    } else {
                        Label("纠错", systemImage: "wand.and.stars")
                            .lineLimit(1)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(isCorrectingTranscript)
            }

            if showTranscriptSearch {
                HStack(spacing: 6) {
                    TextField("搜索本条录音关键词或说话人...", text: $transcriptSearchQuery)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        .submitLabel(.search)
                        .onSubmit { stepSearchMatch(delta: 1) }

                    if !matchedSegmentIDs.isEmpty {
                        Text("\(currentMatchIndex + 1)/\(matchedSegmentIDs.count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Button { stepSearchMatch(delta: -1) } label: {
                            Image(systemName: "chevron.up")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        Button { stepSearchMatch(delta: 1) } label: {
                            Image(systemName: "chevron.down")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    } else if !transcriptSearchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
                        Text("0 条")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let correctionStatus {
                Text(correctionStatus)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var bookmarksStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(sortedBookmarks) { marker in
                    Button {
                        if audioExists {
                            player.play(from: marker.timestamp)
                        }
                        if let segID = segmentID(near: marker.timestamp) {
                            scrollTargetID = segID
                        }
                    } label: {
                        Label(
                            formatDisplayTimestamp(offset: marker.timestamp, createdAt: recording.createdAt, preferClock: preferClockTime),
                            systemImage: "bookmark.fill"
                        )
                            .font(.caption.monospacedDigit())
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(AppTheme.accent.opacity(0.12), in: Capsule())
                            .foregroundStyle(AppTheme.accent)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var aiSummarySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                ForEach(AnalysisTemplate.allCases) { tpl in
                    Button(tpl.rawValue) {
                        selectedTemplate = tpl
                    }
                    .buttonStyle(.bordered)
                    .tint(selectedTemplate == tpl ? AppTheme.ink : Color.secondary)
                    .controlSize(.small)
                }
                Spacer()
            }

            if isAnalyzing {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在流式生成「\(selectedTemplate.rawValue)」...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("停止", role: .destructive) {
                            analysisTask?.cancel()
                            analysisTask = nil
                            isAnalyzing = false
                        }
                        .font(.caption)
                    }
                    if !streamingMarkdown.isEmpty {
                        MarkdownBlockView(source: streamingMarkdown)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
            } else if let record = recording.analyses.first(where: { $0.templateRaw == selectedTemplate.rawValue }) {
                MarkdownBlockView(source: record.contentMarkdown)
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))

                HStack {
                    Button {
                        UIPasteboard.general.string = record.contentMarkdown
                    } label: {
                        Label("复制 Markdown", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    Button("重新生成") { runAIAnalysis() }
                        .buttonStyle(.bordered)
                }
                if let aiError {
                    Text(aiError)
                        .font(.caption)
                        .foregroundStyle(.red)
                    if !aiService.hasAPIKeyForSelectedProfile,
                       let fallback = aiService.firstConfiguredProfile {
                        Button("切换为已存 Key 的「\(fallback.name)」并生成") {
                            aiService.selectProfile(fallback)
                            self.aiError = nil
                            runAIAnalysis()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            } else {
                VStack(spacing: 12) {
                    Button("使用 \(aiService.selectedProfile?.name ?? aiService.selectedProvider.rawValue) 生成「\(selectedTemplate.rawValue)」") {
                        runAIAnalysis()
                    }
                    .buttonStyle(.borderedProminent)
                    if let aiError {
                        Text(aiError)
                            .font(.caption)
                            .foregroundStyle(.red)
                        if !aiService.hasAPIKeyForSelectedProfile,
                           let fallback = aiService.firstConfiguredProfile {
                            Button("切换为已存 Key 的「\(fallback.name)」并生成") {
                                aiService.selectProfile(fallback)
                                self.aiError = nil
                                runAIAnalysis()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
            }
        }
    }

    private var todoSection: some View {
        VStack(spacing: 10) {
            HStack {
                Button {
                    newTodoTitle = ""
                    showAddTodoAlert = true
                } label: {
                    Label("添加待办", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                if !recording.todos.isEmpty {
                    Button {
                        syncTodosToReminders()
                    } label: {
                        Label(isSyncingReminders ? "同步中..." : "同步到提醒事项", systemImage: "checklist")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isSyncingReminders)
                }
            }

            if let remindersStatus {
                Text(remindersStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if recording.todos.isEmpty {
                VStack(spacing: 12) {
                    Text("暂无待办事项，可从逐字稿自动提取或手动添加。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("从逐字稿提取待办清单") {
                        selectedTemplate = .todo
                        selectedSection = 0
                        runAIAnalysis()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isAnalyzing || cachedSegments.isEmpty)
                }
                .padding()
            } else {
                ForEach(recording.todos) { todo in
                    HStack(spacing: 10) {
                        Button {
                            todo.isCompleted.toggle()
                            try? recording.modelContext?.save()
                        } label: {
                            Image(systemName: todo.isCompleted ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(todo.isCompleted ? AppTheme.accent : Color.secondary)
                        }
                        Text(todo.title)
                            .strikethrough(todo.isCompleted)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if todo.syncedToReminders {
                            Text("已同步")
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(AppTheme.accent.opacity(0.12), in: Capsule())
                                .foregroundStyle(AppTheme.accent)
                        }

                        Button(role: .destructive) {
                            recording.todos.removeAll { $0.id == todo.id }
                            try? recording.modelContext?.save()
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(12)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }
    }

    private func runAIAnalysis() {
        let transcript = cachedSegments.map { "[\(formatTime($0.startTime))] \($0.text)" }.joined(separator: "\n")
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            aiError = "当前还没有可用逐字稿，请等待离线转写完成后再分析。"
            return
        }
        analysisTask?.cancel()
        isAnalyzing = true
        streamingMarkdown = ""
        aiError = nil
        let targetTemplate = selectedTemplate

        analysisTask = Task {
            do {
                let finalResult = try await aiService.streamAnalyze(transcript: transcript, template: targetTemplate) { delta in
                    streamingMarkdown += delta
                }
                let content = finalResult.isEmpty ? streamingMarkdown : finalResult
                guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

                recording.analyses.removeAll { $0.templateRaw == targetTemplate.rawValue }
                recording.analyses.append(AIAnalysisRecord(template: targetTemplate, contentMarkdown: content))
                if targetTemplate == .todo {
                    let titles = AnalysisTemplate.extractTodoTitles(from: content)
                    if !titles.isEmpty {
                        recording.todos = titles.map { ActionItem(title: $0) }
                    }
                }
                recording.transcriptEdited = false
                try? recording.modelContext?.save()
                rebuildExportCache()
            } catch is CancellationError {
                aiError = nil
            } catch {
                aiError = error.localizedDescription
            }
            isAnalyzing = false
            analysisTask = nil
        }
    }

    private func correctTranscriptWithAI() {
        isCorrectingTranscript = true
        correctionStatus = nil
        Task {
            do {
                let count = try await aiService.correctTranscriptSegments(cachedSegments)
                recording.refreshPreviewSnippet()
                try? recording.modelContext?.save()
                rebuildExportCache()
                correctionStatus = count > 0 ? "已智能修正 \(count) 处同音错字与标点" : "未发现需要修正的内容"
            } catch {
                correctionStatus = "纠错失败：\(error.localizedDescription)"
            }
            isCorrectingTranscript = false
        }
    }

    private func generateAITitle() {
        let snippet = cachedSegments.prefix(60).map { "[\(formatTime($0.startTime))] \($0.text)" }.joined(separator: "\n")
        guard !snippet.isEmpty else { return }
        Task {
            do {
                let title = try await aiService.suggestTitle(for: snippet)
                if !title.isEmpty {
                    recording.title = title
                    try? recording.modelContext?.save()
                    rebuildExportCache()
                    player.load(url: audioExists ? recording.audioFileURL : nil, title: title)
                }
            } catch {
                aiError = "智能命名失败：\(error.localizedDescription)"
            }
        }
    }

    private func retranscribe(languageCode: String, engine: ASREngineType?) {
        player.stop()
        recording.languageCode = languageCode
        recording.segments = []
        recording.previewSnippet = ""
        recording.activeQwenTaskID = ""
        recording.activeQwenBaseURL = ""
        recording.activeQwenModel = ""
        recording.transcriptEdited = false
        try? recording.modelContext?.save()
        rebuildCachedData()
        queueManager.enqueue(item: recording, modelManager: modelManager, overrideEngine: engine)
    }

    private func syncTodosToReminders() {
        let pending = recording.todos.filter { !$0.syncedToReminders }
        guard !pending.isEmpty else {
            remindersStatus = "全部待办都已同步到系统提醒事项"
            return
        }
        isSyncingReminders = true
        remindersStatus = nil
        Task {
            let store = EKEventStore()
            do {
                let granted = try await store.requestFullAccessToReminders()
                guard granted else {
                    remindersStatus = "未授予提醒事项访问权限，请在系统设置中允许闻声访问提醒事项"
                    isSyncingReminders = false
                    return
                }
                guard let calendar = store.defaultCalendarForNewReminders() else {
                    remindersStatus = "找不到默认提醒事项列表"
                    isSyncingReminders = false
                    return
                }
                var synced = 0
                for todo in pending {
                    let reminder = EKReminder(eventStore: store)
                    reminder.title = todo.title
                    reminder.notes = "来自闻声录音：\(recording.title)"
                    reminder.calendar = calendar
                    try store.save(reminder, commit: false)
                    todo.syncedToReminders = true
                    synced += 1
                }
                try store.commit()
                try? recording.modelContext?.save()
                remindersStatus = "已将 \(synced) 条待办同步到系统「提醒事项」"
            } catch {
                remindersStatus = "同步提醒事项失败：\(error.localizedDescription)"
            }
            isSyncingReminders = false
        }
    }
}

// MARK: - 独立观察播放进度的轻量子视图

private struct CompactPlayerHeaderView: View {
    @ObservedObject var player: AudioPlayerService
    let audioExists: Bool
    let isAudioCleaned: Bool
    let fallbackDuration: TimeInterval
    let baseDate: Date
    let waveformSamples: [Float]
    let bookmarkTimestamps: [TimeInterval]
    @Binding var preferClockTime: Bool
    let onSeekAndSync: (TimeInterval) -> Void

    @State private var scrubPreviewTime: TimeInterval?

    private var effectiveDuration: TimeInterval {
        max(player.duration > 0 ? player.duration : fallbackDuration, 0.01)
    }

    private func rateLabel(_ rate: Float) -> String {
        rate == floor(rate) ? String(format: "%.0fx", rate) : String(format: "%.2gx", rate)
    }

    var body: some View {
        let displayTime = scrubPreviewTime ?? player.currentTime
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                if audioExists {
                    Button {
                        player.toggle()
                    } label: {
                        Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 34))
                            .foregroundStyle(Color.accentColor)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Button {
                            preferClockTime.toggle()
                        } label: {
                            HStack(spacing: 4) {
                                Text("\(formatDisplayTimestamp(offset: displayTime, createdAt: baseDate, preferClock: preferClockTime)) / \(formatDisplayTimestamp(offset: effectiveDuration, createdAt: baseDate, preferClock: preferClockTime))")
                                    .font(.subheadline.monospacedDigit().weight(.semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                                Image(systemName: preferClockTime ? "clock" : "timer")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)

                        if let loadError = player.loadError {
                            Text(loadError)
                                .font(.caption2)
                                .foregroundStyle(.red)
                        } else if preferClockTime {
                            Text("已播 \(formatTime(displayTime)) / \(formatTime(effectiveDuration))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            Text(player.skipSilence && !player.speechRanges.isEmpty ? "自动跳过中间静音段" : "完整连续播放")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()

                    Menu {
                        ForEach([Float(1.0), 1.25, 1.5, 2.0], id: \.self) { rate in
                            Button {
                                player.setRate(rate)
                            } label: {
                                Label(rateLabel(rate), systemImage: player.playbackRate == rate ? "checkmark" : "speedometer")
                            }
                        }
                    } label: {
                        Text(rateLabel(player.playbackRate))
                            .font(.caption.monospacedDigit().weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
                            .foregroundStyle(.primary)
                    }

                    Button {
                        player.skipSilence.toggle()
                    } label: {
                        Label(player.skipSilence ? "跳静音" : "全播", systemImage: player.skipSilence ? "forward.end.fill" : "waveform")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(
                                (player.skipSilence ? Color.accentColor : Color.secondary).opacity(0.14),
                                in: Capsule()
                            )
                            .foregroundStyle(player.skipSilence ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.plain)
                } else {
                    Image(systemName: "waveform.slash")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(isAudioCleaned ? "原音频已清理（仅保留文字）" : "原音频文件不在了（仅保留文字）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(formatTime(fallbackDuration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if audioExists {
                HorizontalWaveformScrubber(
                    progress: min(max(displayTime / effectiveDuration, 0), 1),
                    duration: effectiveDuration,
                    waveformSamples: waveformSamples,
                    speechRanges: player.speechRanges,
                    bookmarkTimestamps: bookmarkTimestamps,
                    onScrubChanged: { t in
                        player.isScrubbing = true
                        scrubPreviewTime = t
                    },
                    onScrubEnded: { t in
                        player.isScrubbing = false
                        scrubPreviewTime = nil
                        onSeekAndSync(t)
                    }
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, audioExists ? 9 : 8)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }
}

/// 播放器底部横向声波总览进度条：支持全段拖动快速寻址，同步定位下方逐字稿瀑布流。
private struct HorizontalWaveformScrubber: View {
    let progress: Double
    let duration: TimeInterval
    let waveformSamples: [Float]
    let speechRanges: [AudioPlayerService.SpeechRange]
    let bookmarkTimestamps: [TimeInterval]
    let onScrubChanged: (TimeInterval) -> Void
    let onScrubEnded: (TimeInterval) -> Void

    var body: some View {
        GeometryReader { geo in
            let w = max(geo.size.width, 1)
            let h = max(geo.size.height, 1)
            Canvas { context, size in
                let pitch: CGFloat = 4.0
                let barW: CGFloat = 2.2
                let barCount = max(Int(size.width / pitch), 1)
                let playX = CGFloat(progress) * size.width

                for i in 0..<barCount {
                    let x = CGFloat(i) * pitch + pitch * 0.5
                    let ratio = Double(i) / Double(barCount)
                    let amp: Float
                    if !waveformSamples.isEmpty {
                        let idx = min(waveformSamples.count - 1, max(0, Int(ratio * Double(waveformSamples.count))))
                        amp = min(max(waveformSamples[idx], 0.14), 1.0)
                    } else {
                        let t = ratio * duration
                        if speechRanges.contains(where: { t >= $0.start && t <= $0.end }) {
                            amp = Float(0.45 + 0.4 * abs(sin(Double(i) * 0.6)))
                        } else {
                            amp = 0.16
                        }
                    }
                    let barH = max(3, CGFloat(amp) * (size.height - 4))
                    let rect = CGRect(x: x - barW * 0.5, y: (size.height - barH) * 0.5, width: barW, height: barH)
                    let color: Color = x <= playX ? Color.accentColor : Color.secondary.opacity(0.32)
                    context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(color))
                }

                for bm in bookmarkTimestamps {
                    let bx = CGFloat(min(max(bm / duration, 0), 1)) * size.width
                    let dot = CGRect(x: bx - 2.5, y: 0, width: 5, height: 5)
                    context.fill(Path(ellipseIn: dot), with: .color(AppTheme.ink))
                }

                let thumb = CGRect(x: min(max(playX, 1.5), size.width - 1.5) - 1.5, y: 0, width: 3, height: size.height)
                context.fill(Path(roundedRect: thumb, cornerRadius: 1.5), with: .color(AppTheme.accent))
            }
            .frame(width: w, height: h)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let ratio = Double(min(max(value.location.x / w, 0), 1))
                        onScrubChanged(ratio * duration)
                    }
                    .onEnded { value in
                        let ratio = Double(min(max(value.location.x / w, 0), 1))
                        onScrubEnded(ratio * duration)
                    }
            )
        }
        .frame(height: 22)
    }
}

/// 瀑布流单行：右侧卡片决定行高，左侧连续时间脊线与自适应声波严格同行对齐，支持卡片内直接原位编辑。
private struct TranscriptWaterfallRow: View {
    let segment: TranscriptSegment
    let createdAt: Date
    let totalDuration: TimeInterval
    let preferClockTime: Bool
    let waveformSamples: [Float]
    let audioExists: Bool
    let isFirst: Bool
    let isLast: Bool
    let isCurrent: Bool
    let isPlayed: Bool
    let isSearchMatch: Bool
    let hasBookmark: Bool
    let isEditing: Bool
    @Binding var inlineEditText: String
    var focusedSegmentID: FocusState<UUID?>.Binding
    let onTapPlay: () -> Void
    let onStartEdit: () -> Void
    let onSaveEdit: () -> Void
    let onCancelEdit: () -> Void

    private var gutterWidth: CGFloat { 62 }

    var body: some View {
        rightCard
            .padding(.leading, gutterWidth + 6)
            .padding(.bottom, isLast ? 0 : 6)
            .overlay(alignment: .topLeading) {
                leftTimelineGutter
                    .frame(width: gutterWidth)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onTapPlay)
            }
    }

    private var leftTimelineGutter: some View {
        ZStack(alignment: .topLeading) {
            Canvas { context, size in
                let spineX: CGFloat = size.width - 5.5
                let dotY: CGFloat = 15.0
                let topY: CGFloat = isFirst ? dotY : 0
                let bottomY: CGFloat = isLast ? min(dotY, size.height) : size.height

                // 连续贯穿的单一垂直时间脊线（零错位、零断档）
                if bottomY > topY {
                    let spineRect = CGRect(x: spineX - 0.75, y: topY, width: 1.5, height: bottomY - topY)
                    let spineColor: Color = (isPlayed || isCurrent) ? AppTheme.accent.opacity(0.45) : Color.secondary.opacity(0.22)
                    context.fill(Path(spineRect), with: .color(spineColor))
                }

                // 自适应高度的迷你声波（仅在卡片剩余高度充足时绘制，短单行卡绝不溢出）
                let waveTop: CGFloat = 27.0
                let waveBottom: CGFloat = size.height - (isLast ? 8.0 : 12.0)
                let availH = waveBottom - waveTop
                if availH >= 10, (audioExists || !waveformSamples.isEmpty) {
                    let pitch: CGFloat = 4.2
                    let barH: CGFloat = 2.0
                    let count = min(14, max(Int(availH / pitch), 1))
                    let startRatio = min(max(segment.startTime / max(totalDuration, 0.01), 0), 1)
                    let endRatio = min(max(max(segment.endTime, segment.startTime + 1.0) / max(totalDuration, 0.01), startRatio), 1)
                    let maxBarW: CGFloat = max(spineX - 16.0, 14.0)

                    for idx in 0..<count {
                        let y = waveTop + CGFloat(idx) * pitch
                        let frac = count > 1 ? Double(idx) / Double(count - 1) : 0.5
                        let ratio = startRatio + (endRatio - startRatio) * frac
                        let baseAmp: Float
                        if !waveformSamples.isEmpty {
                            let sIdx = min(waveformSamples.count - 1, max(0, Int(ratio * Double(waveformSamples.count))))
                            baseAmp = waveformSamples[sIdx]
                        } else {
                            baseAmp = 0.55
                        }
                        // 长录音采样稀疏时叠加平滑语调起伏，避免每行声波千篇一律
                        let phase = segment.startTime * 1.37 + Double(idx) * 1.15
                        let mod = Float(0.68 + 0.32 * sin(phase))
                        let amp = min(max(baseAmp * mod, 0.2), 1.0)
                        let w = max(4.0, CGFloat(amp) * maxBarW)
                        let barRect = CGRect(x: spineX - 7.0 - w, y: y, width: w, height: barH)
                        let barColor: Color = isCurrent
                            ? AppTheme.accent.opacity(0.88)
                            : (isPlayed ? AppTheme.accent.opacity(0.42) : Color.secondary.opacity(0.28))
                        context.fill(Path(roundedRect: barRect, cornerRadius: 1.0), with: .color(barColor))
                    }
                }

                // 时间节点圆点（与卡片首行中心精确齐平）
                let radius: CGFloat = isCurrent ? 4.5 : 3.5
                let dotRect = CGRect(x: spineX - radius, y: dotY - radius, width: radius * 2, height: radius * 2)
                let fillColor: Color = isCurrent ? AppTheme.accent : (hasBookmark ? AppTheme.ink : Color(.systemBackground))
                let strokeColor: Color = (isCurrent || isPlayed) ? AppTheme.accent : (hasBookmark ? AppTheme.ink : Color.secondary.opacity(0.45))
                context.fill(Path(ellipseIn: dotRect), with: .color(fillColor))
                context.stroke(Path(ellipseIn: dotRect), with: .color(strokeColor), lineWidth: 1.6)
            }

            Text(formatDisplayTimestamp(offset: segment.startTime, createdAt: createdAt, preferClock: preferClockTime))
                .font(.system(size: 10.5, weight: isCurrent ? .bold : .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(isCurrent ? AppTheme.accent : (isPlayed ? AppTheme.accent.opacity(0.8) : Color.secondary))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(width: gutterWidth - 11, alignment: .trailing)
                .padding(.top, 8.5)
        }
    }

    private var rightCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 4) {
                    if !segment.speakerLabel.isEmpty || hasBookmark {
                        HStack(spacing: 6) {
                            if !segment.speakerLabel.isEmpty {
                                Text(segment.speakerLabel)
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(AppTheme.ink.opacity(0.08), in: Capsule())
                                    .foregroundStyle(AppTheme.ink)
                            }
                            if hasBookmark {
                                Label("重点", systemImage: "bookmark.fill")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(AppTheme.accent)
                            }
                        }
                    }

                    if isEditing {
                        TextField("修正这段逐字稿...", text: $inlineEditText, axis: .vertical)
                            .font(.body)
                            .lineLimit(1...8)
                            .focused(focusedSegmentID, equals: segment.id)
                            .textFieldStyle(.plain)
                            .padding(8)
                            .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(AppTheme.accent.opacity(0.55), lineWidth: 1)
                            )
                    } else {
                        Text(segment.text)
                            .font(.body)
                            .fontWeight(isCurrent ? .semibold : .regular)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                if !isEditing {
                    VStack(spacing: 4) {
                        if audioExists {
                            Button(action: onTapPlay) {
                                Image(systemName: isCurrent ? "speaker.wave.2.fill" : "play.fill")
                                    .font(.caption2)
                                    .foregroundStyle(isCurrent ? AppTheme.accent : Color.secondary)
                                    .padding(4)
                            }
                            .buttonStyle(.plain)
                        }
                        Button(action: onStartEdit) {
                            Image(systemName: "pencil")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(4)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if isEditing {
                HStack(spacing: 8) {
                    Spacer()
                    Button("取消", action: onCancelEdit)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.secondary.opacity(0.14), in: Capsule())
                        .foregroundStyle(.primary)
                        .buttonStyle(.plain)

                    Button("保存", action: onSaveEdit)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(AppTheme.ink, in: Capsule())
                        .foregroundStyle(AppTheme.inkForeground)
                        .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            isEditing
            ? AppTheme.accent.opacity(0.10)
            : (isCurrent
               ? AppTheme.accent.opacity(0.12)
               : (isSearchMatch ? AppTheme.ink.opacity(0.08) : AppTheme.cardSurface)),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(
                    isEditing ? AppTheme.accent.opacity(0.45) : (isCurrent ? AppTheme.accent.opacity(0.28) : Color.clear),
                    lineWidth: 0.8
                )
        )
    }
}
