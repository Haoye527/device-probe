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
    @State private var editingSegment: TranscriptSegment?
    @State private var editBuffer = ""

    @State private var showRenameAlert = false
    @State private var renameBuffer = ""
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
    @State private var visibleSegmentTimes: [UUID: TimeInterval] = [:]

    private var player: AudioPlayerService { playerHolder.player }

    private var audioExists: Bool {
        guard let url = recording.audioFileURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    private var visibleTimeSpan: ClosedRange<TimeInterval>? {
        guard let minT = visibleSegmentTimes.values.min(),
              let maxT = visibleSegmentTimes.values.max() else { return nil }
        return minT...max(maxT, minT + 1.0)
    }

    var body: some View {
        detailContentWithLifecycle
            .alert("编辑逐字稿", isPresented: Binding(
                get: { editingSegment != nil },
                set: { if !$0 { editingSegment = nil } }
            )) {
                TextField("修正文字", text: $editBuffer)
                Button("保存") {
                    editingSegment?.text = editBuffer
                    recording.transcriptEdited = true
                    recording.refreshPreviewSnippet()
                    try? recording.modelContext?.save()
                    editingSegment = nil
                    rebuildExportCache()
                }
                Button("取消", role: .cancel) { editingSegment = nil }
            }
            .alert("重命名录音", isPresented: $showRenameAlert) {
                TextField("输入标题", text: $renameBuffer)
                Button("保存") {
                    let clean = renameBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty {
                        recording.title = clean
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
            .padding([.horizontal, .top])
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color(.systemGroupedBackground))
            .navigationTitle(recording.title)
            .navigationBarTitleDisplayMode(.inline)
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
        VStack(spacing: 12) {
            CompactPlayerHeaderView(
                player: player,
                audioExists: audioExists,
                isAudioCleaned: recording.isAudioCleaned,
                fallbackDuration: recording.duration,
                baseDate: recording.createdAt,
                preferClockTime: $preferClockTime
            )

            if !sortedBookmarks.isEmpty {
                bookmarksStrip
            }

            if recording.transcriptEdited {
                HStack {
                    Text("逐字稿已修订，建议重新生成 AI 摘要")
                        .font(.caption)
                    Spacer()
                    Button("重新分析") { runAIAnalysis() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                }
                .padding(10)
                .background(Color.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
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
                        .padding(.bottom, 96)
                }
            } else if selectedSection == 1 {
                transcriptWithLeftProgressBar
                    .padding(.bottom, 88)
            } else {
                ScrollView {
                    todoSection
                        .padding(.bottom, 96)
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var detailToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button {
                recording.isStarred.toggle()
                try? recording.modelContext?.save()
            } label: {
                Image(systemName: recording.isStarred ? "star.fill" : "star")
                    .foregroundStyle(recording.isStarred ? Color.yellow : Color.secondary)
            }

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
                        Button("自动识别（TinyLID）") {
                            retranscribe(languageCode: "auto")
                        }
                        Divider()
                        ForEach(OfflineModelID.allLanguages) { lang in
                            Button("\(lang.name)（\(lang.code)）") {
                                retranscribe(languageCode: lang.code)
                            }
                        }
                    } label: {
                        Label("切换语种重新转写", systemImage: "arrow.clockwise")
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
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

    // MARK: - 左侧竖向动态声波时间线（支持放大/缩小/点选定位/与右侧对齐）+ 右侧逐字稿

    private var transcriptWithLeftProgressBar: some View {
        HStack(alignment: .top, spacing: 10) {
            LeftVerticalProgressRailView(
                player: player,
                audioExists: audioExists,
                fallbackDuration: recording.duration,
                baseDate: recording.createdAt,
                preferClockTime: preferClockTime,
                waveformSamples: recording.waveformSamples,
                bookmarkTimestamps: sortedBookmarks.map { $0.timestamp },
                segmentCount: cachedSegments.count,
                visibleTimeSpan: visibleTimeSpan,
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
            .frame(width: 102)
            .frame(maxHeight: .infinity)

            ScrollViewReader { scrollProxy in
                ScrollView {
                    LazyVStack(spacing: 10) {
                        if !cachedSegments.isEmpty {
                            transcriptActionBar
                        }
                        if cachedSegments.isEmpty {
                            Text("等待离线转写...")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding()
                        } else {
                            ForEach(cachedSegments) { seg in
                                TranscriptSegmentRowView(
                                    segment: seg,
                                    createdAt: recording.createdAt,
                                    preferClockTime: preferClockTime,
                                    isCurrent: seg.id == activeSegmentID,
                                    isSearchMatch: matchedSegmentSet.contains(seg.id),
                                    hasBookmark: bookmarkedSegmentIDs.contains(seg.id),
                                    onTapPlay: {
                                        if audioExists {
                                            player.play(from: seg.startTime)
                                        }
                                    },
                                    onTapEdit: {
                                        editBuffer = seg.text
                                        editingSegment = seg
                                    }
                                )
                                .id(seg.id)
                                .onAppear {
                                    visibleSegmentTimes[seg.id] = seg.startTime
                                }
                                .onDisappear {
                                    visibleSegmentTimes.removeValue(forKey: seg.id)
                                }
                            }
                        }
                    }
                }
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
            HStack(spacing: 8) {
                Text("\(recording.languageCode == "auto" ? "自动识别" : OfflineModelID.languageName(forCode: recording.languageCode)) · \(cachedSegments.count) 段")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 4)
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
                            Text("纠错中...")
                                .lineLimit(1)
                        }
                    } else {
                        Label("AI 同音纠错", systemImage: "wand.and.stars")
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
                            .background(Color.orange.opacity(0.15), in: Capsule())
                            .foregroundStyle(.orange)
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
                    .tint(selectedTemplate == tpl ? Color.blue : Color.secondary)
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
                        Text.markdown(streamingMarkdown)
                            .font(.body)
                            .textSelection(.enabled)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
            } else if let record = recording.analyses.first(where: { $0.templateRaw == selectedTemplate.rawValue }) {
                Text.markdown(record.contentMarkdown)
                    .font(.body)
                    .textSelection(.enabled)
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
                                .foregroundStyle(todo.isCompleted ? Color.green : Color.secondary)
                        }
                        Text(todo.title)
                            .strikethrough(todo.isCompleted)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if todo.syncedToReminders {
                            Text("已同步")
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.15), in: Capsule())
                                .foregroundStyle(.green)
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

    private func retranscribe(languageCode: String) {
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
        queueManager.enqueue(item: recording, modelManager: modelManager)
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
    @Binding var preferClockTime: Bool

    private var effectiveDuration: TimeInterval {
        max(player.duration > 0 ? player.duration : fallbackDuration, 0.01)
    }

    private func rateLabel(_ rate: Float) -> String {
        rate == floor(rate) ? String(format: "%.0fx", rate) : String(format: "%.2gx", rate)
    }

    var body: some View {
        HStack(spacing: 10) {
            if audioExists {
                Button {
                    player.toggle()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 36))
                        .foregroundStyle(Color.accentColor)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Button {
                        preferClockTime.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Text("\(formatDisplayTimestamp(offset: player.currentTime, createdAt: baseDate, preferClock: preferClockTime)) / \(formatDisplayTimestamp(offset: effectiveDuration, createdAt: baseDate, preferClock: preferClockTime))")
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
                        Text("已播 \(formatTime(player.currentTime)) / \(formatTime(effectiveDuration)) · \(player.skipSilence && !player.speechRanges.isEmpty ? "跳静音" : "完整")")
                            .font(.caption2)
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
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }
}

/// 左侧竖向声波时间轴：
/// 1. 离散对称声波条（随音量长短变化），播放时伴随行进波纹与高亮推进动画；
/// 2. 支持放大/缩小（按钮 + 双指捏合，最高匹配右侧文字长度密度）与点选/拖动精准定位并同步右侧滚动；
/// 3. 半透明可见窗指示右侧当前阅读位置，确保左右对齐。
private struct LeftVerticalProgressRailView: View {
    @ObservedObject var player: AudioPlayerService
    let audioExists: Bool
    let fallbackDuration: TimeInterval
    let baseDate: Date
    let preferClockTime: Bool
    let waveformSamples: [Float]
    let bookmarkTimestamps: [TimeInterval]
    let segmentCount: Int
    let visibleTimeSpan: ClosedRange<TimeInterval>?
    let onSeekAndSync: (TimeInterval) -> Void

    @State private var zoomScale: CGFloat = 1.0
    @State private var gestureBaseZoom: CGFloat = 1.0
    @State private var scrubPreviewTime: TimeInterval?

    private var total: TimeInterval {
        max(player.duration > 0 ? player.duration : fallbackDuration, 0.01)
    }

    private var maxZoom: CGFloat {
        // 录音越长/分段越多允许放得越大，便于精确点选与对齐文字长度
        min(max(CGFloat(segmentCount) / 14.0, 8.0), 32.0)
    }

    var body: some View {
        let displayTime = scrubPreviewTime ?? player.currentTime
        let progress = min(max(displayTime / total, 0), 1)

        return VStack(spacing: 5) {
            // 缩放按钮组：放大 / 当前倍率 / 缩小（加大触控热区）
            HStack(spacing: 3) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        zoomScale = max(1.0, zoomScale / 1.8)
                    }
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 11, weight: .bold))
                        .frame(width: 26, height: 24)
                        .background(Color.accentColor.opacity(zoomScale <= 1.01 ? 0.05 : 0.12), in: Circle())
                }
                .disabled(zoomScale <= 1.01)

                Text(zoomScale < 1.05 ? "全览" : "\(Int(round(zoomScale)))x")
                    .font(.system(size: 10, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 22)
                    .lineLimit(1)

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        zoomScale = min(maxZoom, zoomScale * 1.8)
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .bold))
                        .frame(width: 26, height: 24)
                        .background(Color.accentColor.opacity(zoomScale >= maxZoom - 0.1 ? 0.05 : 0.12), in: Circle())
                }
                .disabled(zoomScale >= maxZoom - 0.1)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)

            Text(formatDisplayTimestamp(offset: displayTime, createdAt: baseDate, preferClock: preferClockTime))
                .font(.system(size: 10, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(Color.accentColor)
                .lineLimit(1)

            GeometryReader { outerGeo in
                let viewportH = max(outerGeo.size.height, 80)
                let contentH = viewportH * zoomScale
                let playheadSlot = Int(progress * 120)

                ScrollViewReader { railProxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        ZStack(alignment: .top) {
                            if zoomScale <= 1.05 {
                                waveformCanvas(height: contentH, progress: progress)
                                    .frame(width: outerGeo.size.width, height: contentH)
                                    .contentShape(Rectangle())
                                    .gesture(
                                        DragGesture(minimumDistance: 0)
                                            .onChanged { value in
                                                let t = timeForY(value.location.y, totalHeight: contentH)
                                                player.isScrubbing = true
                                                scrubPreviewTime = t
                                            }
                                            .onEnded { value in
                                                let t = timeForY(value.location.y, totalHeight: contentH)
                                                player.isScrubbing = false
                                                scrubPreviewTime = nil
                                                onSeekAndSync(t)
                                            }
                                    )
                            } else {
                                waveformCanvas(height: contentH, progress: progress)
                                    .frame(width: outerGeo.size.width, height: contentH)
                                    .contentShape(Rectangle())
                                    .onTapGesture { location in
                                        let t = timeForY(location.y, totalHeight: contentH)
                                        onSeekAndSync(t)
                                    }
                                    .gesture(
                                        LongPressGesture(minimumDuration: 0.15)
                                            .sequenced(before: DragGesture(minimumDistance: 0))
                                            .onChanged { value in
                                                if case .second(true, let drag?) = value {
                                                    let t = timeForY(drag.location.y, totalHeight: contentH)
                                                    player.isScrubbing = true
                                                    scrubPreviewTime = t
                                                }
                                            }
                                            .onEnded { value in
                                                if case .second(true, let drag?) = value {
                                                    let t = timeForY(drag.location.y, totalHeight: contentH)
                                                    player.isScrubbing = false
                                                    scrubPreviewTime = nil
                                                    onSeekAndSync(t)
                                                }
                                            }
                                    )
                            }

                            // 使用真实布局高度定位播放头锚点（offset 不改变 ScrollViewReader 锚点坐标）
                            VStack(spacing: 0) {
                                Color.clear
                                    .frame(width: 1, height: max(0, min(contentH - 1, CGFloat(progress) * contentH)))
                                Color.clear
                                    .frame(width: 1, height: 1)
                                    .id("rail_playhead")
                            }
                            .allowsHitTesting(false)
                        }
                    }
                    .onChange(of: playheadSlot) { _, _ in
                        guard zoomScale > 1.05, player.isPlaying || scrubPreviewTime != nil else { return }
                        railProxy.scrollTo("rail_playhead", anchor: .center)
                    }
                    .onChange(of: zoomScale) { _, _ in
                        DispatchQueue.main.async {
                            railProxy.scrollTo("rail_playhead", anchor: .center)
                        }
                    }
                }
                .simultaneousGesture(
                    MagnificationGesture()
                        .onChanged { val in
                            zoomScale = min(maxZoom, max(1.0, gestureBaseZoom * val))
                        }
                        .onEnded { _ in
                            gestureBaseZoom = zoomScale
                        }
                )
            }

            Text(formatDisplayTimestamp(offset: total, createdAt: baseDate, preferClock: preferClockTime))
                .font(.system(size: 10, weight: .regular, design: .rounded).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 3)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
        .onAppear { gestureBaseZoom = zoomScale }
    }

    private func waveformCanvas(height: CGFloat, progress: Double) -> some View {
        // 先把绘制要用的值全部绑成不可变局部常量，再交给独立静态绘制函数，
        // 避免 Canvas 闭包里混着视图状态访问导致 Release 全模块类型推导超时。
        let totalValue: TimeInterval = total
        let baseDateValue: Date = baseDate
        let useClockTime: Bool = preferClockTime
        let samples: [Float] = waveformSamples
        let bookmarks: [TimeInterval] = bookmarkTimestamps
        let span: ClosedRange<TimeInterval>? = visibleTimeSpan
        let speechRanges: [AudioPlayerService.SpeechRange] = player.speechRanges
        let playing: Bool = player.isPlaying
        let hasAudio: Bool = audioExists
        return TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: !playing)) { timeline in
            Canvas { context, size in
                Self.drawWaveform(
                    context: &context,
                    size: size,
                    progress: progress,
                    total: totalValue,
                    baseDate: baseDateValue,
                    preferClockTime: useClockTime,
                    waveformSamples: samples,
                    bookmarkTimestamps: bookmarks,
                    visibleTimeSpan: span,
                    speechRanges: speechRanges,
                    isPlaying: playing,
                    audioExists: hasAudio,
                    phase: timeline.date.timeIntervalSinceReferenceDate * 7.5
                )
            }
        }
    }

    private static func drawWaveform(
        context: inout GraphicsContext,
        size: CGSize,
        progress: Double,
        total: TimeInterval,
        baseDate: Date,
        preferClockTime: Bool,
        waveformSamples: [Float],
        bookmarkTimestamps: [TimeInterval],
        visibleTimeSpan: ClosedRange<TimeInterval>?,
        speechRanges: [AudioPlayerService.SpeechRange],
        isPlaying: Bool,
        audioExists: Bool,
        phase: Double
    ) {
        let playY: CGFloat = CGFloat(progress) * size.height
        let rulerWidth: CGFloat = 46
        let waveLeft: CGFloat = rulerWidth + 2
        let waveWidth: CGFloat = max(size.width - waveLeft - 6, 22)
        let centerX: CGFloat = waveLeft + waveWidth * 0.5
        let maxBarWidth: CGFloat = waveWidth

        // 右侧文字当前可视区域在左侧时间轴上的对齐高亮带
        if let span = visibleTimeSpan {
            let topY: CGFloat = max(0, CGFloat(span.lowerBound / total) * size.height)
            let botY: CGFloat = min(size.height, CGFloat(span.upperBound / total) * size.height)
            let bandH: CGFloat = max(8, botY - topY)
            let bandRect = CGRect(x: 2, y: topY, width: size.width - 4, height: bandH)
            context.fill(Path(roundedRect: bandRect, cornerRadius: 4), with: .color(Color.accentColor.opacity(0.09)))
        }

        // 中间时间刻度尺（随缩放自动加密，支持真实时刻/相对偏移切换）
        let tickIntervals: Int = {
            if size.height < 220 { return 2 }
            for candidate in [32, 16, 8, 4] {
                if size.height / CGFloat(candidate) >= 72 {
                    return candidate
                }
            }
            return 4
        }()

        for k in 1..<tickIntervals {
            let ratio: Double = Double(k) / Double(tickIntervals)
            let tickY: CGFloat = CGFloat(ratio) * size.height
            let tickTime: TimeInterval = ratio * total
            let hairline = CGRect(x: rulerWidth, y: tickY, width: size.width - rulerWidth - 2, height: 0.6)
            context.fill(Path(hairline), with: .color(Color.secondary.opacity(0.22)))

            let labelText: String = formatDisplayTimestamp(offset: tickTime, createdAt: baseDate, preferClock: preferClockTime)
            let label = Text(labelText)
                .font(.system(size: 8.5, weight: .medium, design: .rounded).monospacedDigit())
                .foregroundColor(Color.secondary.opacity(0.85))
            context.draw(label, at: CGPoint(x: 2, y: tickY), anchor: .leading)
        }

        // 竖向对称离散声波条（更宽更清晰，每 4.5pt 一条）
        let pitch: CGFloat = 4.5
        let barThickness: CGFloat = 2.8
        let count: Int = max(Int(size.height / pitch), 1)

        for i in 0..<count {
            let y: CGFloat = CGFloat(i) * pitch + pitch * 0.5
            let barRatio: Double = Double(i) / Double(count)
            var amp: Float = sampleAmplitude(
                at: barRatio,
                barIndex: i,
                total: total,
                waveformSamples: waveformSamples,
                speechRanges: speechRanges
            )

            // 播放时靠近播放头的波形条呈现行进动感波纹
            let dist: CGFloat = abs(y - playY)
            if isPlaying && dist < 26 {
                let proximity: Double = 1.0 - Double(dist / 26.0)
                let ripple: Double = 1.0 + 0.28 * proximity * (0.5 + 0.5 * sin(phase - Double(i) * 0.65))
                amp = min(1.0, amp * Float(ripple))
            }

            let barW: CGFloat = max(3.5, CGFloat(amp) * maxBarWidth)
            let rect = CGRect(
                x: centerX - barW * 0.5,
                y: y - barThickness * 0.5,
                width: barW,
                height: barThickness
            )

            let color: Color
            if y <= playY {
                color = (isPlaying && dist < 14) ? Color.accentColor : Color.accentColor.opacity(0.82)
            } else {
                color = Color.secondary.opacity(0.32)
            }
            context.fill(Path(roundedRect: rect, cornerRadius: barThickness * 0.5), with: .color(color))
        }

        // 重点标记橙点
        for ts in bookmarkTimestamps {
            let markerY: CGFloat = min(max(CGFloat(ts / total) * size.height, 4), size.height - 4)
            let dotRect = CGRect(x: size.width - 7, y: markerY - 3, width: 6, height: 6)
            context.fill(Path(ellipseIn: dotRect), with: .color(Color.orange))
        }

        // 推进中的播放指针线与高亮点
        if audioExists {
            let clampedY: CGFloat = min(max(playY, 2), size.height - 2)
            let lineRect = CGRect(x: waveLeft - 2, y: clampedY - 1, width: size.width - waveLeft, height: 2)
            context.fill(Path(roundedRect: lineRect, cornerRadius: 1), with: .color(Color.accentColor))

            let outerDot = CGRect(x: centerX - 5, y: clampedY - 5, width: 10, height: 10)
            let innerDot = CGRect(x: centerX - 3, y: clampedY - 3, width: 6, height: 6)
            context.fill(Path(ellipseIn: outerDot), with: .color(Color.white))
            context.fill(Path(ellipseIn: innerDot), with: .color(Color.accentColor))
        }
    }

    private static func sampleAmplitude(
        at ratio: Double,
        barIndex: Int,
        total: TimeInterval,
        waveformSamples: [Float],
        speechRanges: [AudioPlayerService.SpeechRange]
    ) -> Float {
        let time: TimeInterval = ratio * total
        if !waveformSamples.isEmpty {
            let idx: Int = min(waveformSamples.count - 1, max(0, Int(ratio * Double(waveformSamples.count))))
            let raw: Float = waveformSamples[idx]
            return min(max(raw, 0.08), 1.0)
        }
        // 无波形数据时，依据人声区间与静音区间生成自然竖向声波起伏
        if speechRanges.contains(where: { time >= $0.start && time <= $0.end }) {
            let wave: Double = 0.45 + 0.45 * abs(sin(Double(barIndex) * 0.63) * cos(Double(barIndex) * 0.27))
            return Float(wave)
        }
        return 0.09
    }

    private func timeForY(_ y: CGFloat, totalHeight: CGFloat) -> TimeInterval {
        let clamped = min(max(y, 0), max(totalHeight, 1))
        return Double(clamped / max(totalHeight, 1)) * total
    }
}

private struct TranscriptSegmentRowView: View {
    let segment: TranscriptSegment
    let createdAt: Date
    let preferClockTime: Bool
    let isCurrent: Bool
    let isSearchMatch: Bool
    let hasBookmark: Bool
    let onTapPlay: () -> Void
    let onTapEdit: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(formatDisplayTimestamp(offset: segment.startTime, createdAt: createdAt, preferClock: preferClockTime))
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(isCurrent ? Color.accentColor : Color.blue)
                    if !segment.speakerLabel.isEmpty {
                        Text(segment.speakerLabel)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.purple.opacity(0.14), in: Capsule())
                            .foregroundStyle(.purple)
                    }
                    if hasBookmark {
                        Image(systemName: "bookmark.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                Text(segment.text)
                    .font(.body)
                    .fontWeight(isCurrent ? .semibold : .regular)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Button(action: onTapEdit) {
                Image(systemName: "pencil")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(
            isCurrent
            ? Color.accentColor.opacity(0.14)
            : (isSearchMatch ? Color.orange.opacity(0.14) : Color(.secondarySystemGroupedBackground)),
            in: RoundedRectangle(cornerRadius: 12)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onTapPlay)
    }
}
