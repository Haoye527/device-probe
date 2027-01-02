import SwiftUI
import SwiftData
import UIKit

/// 「回顾」页：按日期展示「当日概览」卡片、分类总结卡（如工作信息总结）、当日手记与快速刷新/复制。
struct ReviewView: View {
    var onViewDayInTimeline: ((Date) -> Void)? = nil

    private enum DisplayFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case summaryOnly = "仅概览与总结"
        case notesOnly = "仅看手记"
        var id: String { rawValue }
    }

    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var aiService: AIService
    @EnvironmentObject private var queueManager: TranscriptionQueueManager

    @Query(sort: \RecordingItem.createdAt, order: .reverse) private var allRecordings: [RecordingItem]
    @Query(sort: \DailyJournalNote.createdAt, order: .reverse) private var allNotes: [DailyJournalNote]
    @Query(sort: \DailyReviewRecord.updatedAt, order: .reverse) private var allReviews: [DailyReviewRecord]

    @State private var selectedDate = Date()
    @State private var displayFilter: DisplayFilter = .all
    @State private var isGenerating = false
    @State private var errorMessage: String?
    @State private var copyFeedback: String?
    @State private var showNoteSheet = false
    @State private var editingNote: DailyJournalNote?
    @State private var noteDraft = ""
    @State private var showDayRecordings = false

    private static let topDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy.MM.dd · EEE"
        return f
    }()

    private static let timeHMFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private var selectedDayKey: String {
        dayKeyString(for: selectedDate)
    }

    private var activeRecordings: [RecordingItem] {
        allRecordings.filter { !$0.isDeleted }
    }

    private var dayRecordings: [RecordingItem] {
        let cal = Calendar.current
        return activeRecordings.filter { cal.isDate($0.createdAt, inSameDayAs: selectedDate) }
    }

    private var dayNotes: [DailyJournalNote] {
        allNotes.filter { $0.dayKey == selectedDayKey }
    }

    private var currentReview: DailyReviewRecord? {
        allReviews.first { $0.dayKey == selectedDayKey }
    }

    private var activeDayKeys: Set<String> {
        var keys = Set(activeRecordings.map { dayKeyString(for: $0.createdAt) })
        for n in allNotes { keys.insert(n.dayKey) }
        for r in allReviews { keys.insert(r.dayKey) }
        return keys
    }

    private var totalDaySources: Int {
        dayRecordings.filter { $0.hasValidTranscript || !$0.analyses.isEmpty }.count + dayNotes.count
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                reviewHeader

                WeekDateStrip(selectedDate: $selectedDate, activeDayKeys: activeDayKeys)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)

                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let copyFeedback {
                            Text(copyFeedback)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(AppTheme.accent)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(AppTheme.accent.opacity(0.10), in: Capsule())
                        }

                        if let errorMessage {
                            Text(errorMessage)
                                .font(.caption)
                                .foregroundStyle(AppTheme.danger)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(AppTheme.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                        }

                        if displayFilter != .notesOnly {
                            overviewCard
                            categorySummaryCards
                        }

                        if displayFilter != .summaryOnly {
                            journalNotesCard
                            dayRecordingsCard
                        }

                        Color.clear
                            .frame(height: queueManager.hasBottomHUD ? 148 : 84)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                }
            }
            .background(AppTheme.pageBackground)
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $showNoteSheet) {
                noteEditorSheet
            }
        }
    }

    private var reviewHeader: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(Self.topDateFormatter.string(from: selectedDate))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

            HStack(alignment: .center, spacing: 8) {
                Text("回顾")
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(.primary)

                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        selectedDate = Date()
                    }
                } label: {
                    Text("回今天")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Calendar.current.isDateInToday(selectedDate) ? AppTheme.inkForeground : Color.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            Calendar.current.isDateInToday(selectedDate) ? AppTheme.ink : AppTheme.cardSurface,
                            in: Capsule()
                        )
                        .overlay(Capsule().stroke(AppTheme.borderSubtle, lineWidth: 0.8))
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                Button {
                    editingNote = nil
                    noteDraft = ""
                    showNoteSheet = true
                } label: {
                    Text("手记")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppTheme.inkForeground)
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background(AppTheme.ink, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    generateReview()
                } label: {
                    Group {
                        if isGenerating {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 13, weight: .semibold))
                        }
                    }
                    .foregroundStyle(.primary)
                    .frame(width: 32, height: 32)
                    .background(AppTheme.cardSurface, in: Circle())
                    .overlay(Circle().stroke(AppTheme.borderSubtle, lineWidth: 0.8))
                }
                .buttonStyle(.plain)
                .disabled(isGenerating || totalDaySources == 0)
                .opacity((isGenerating || totalDaySources == 0) ? 0.38 : 1.0)
                .accessibilityLabel("生成或刷新回顾")

                Button {
                    copyFullReviewMarkdown()
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 32, height: 32)
                        .background(AppTheme.cardSurface, in: Circle())
                        .overlay(Circle().stroke(AppTheme.borderSubtle, lineWidth: 0.8))
                }
                .buttonStyle(.plain)
                .disabled(currentReview == nil && dayNotes.isEmpty)
                .opacity((currentReview == nil && dayNotes.isEmpty) ? 0.38 : 1.0)
                .accessibilityLabel("复制当日回顾")

                Menu {
                    ForEach(DisplayFilter.allCases) { f in
                        Button {
                            displayFilter = f
                        } label: {
                            Label(f.rawValue, systemImage: displayFilter == f ? "checkmark" : "line.3.horizontal.decrease")
                        }
                    }
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 32, height: 32)
                        .background(AppTheme.cardSurface, in: Circle())
                        .overlay(Circle().stroke(AppTheme.borderSubtle, lineWidth: 0.8))
                }
                .accessibilityLabel("回顾显示筛选")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    // MARK: - 当日概览卡片

    private var overviewCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("当日概览")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.primary)

                if let review = currentReview {
                    Text(Self.timeHMFormatter.string(from: review.updatedAt))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if totalDaySources > review.sourceCount {
                        Button("有新内容 · 刷新") {
                            generateReview()
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AppTheme.accent)
                        .buttonStyle(.plain)
                    }
                }

                Spacer()

                if let review = currentReview {
                    Button {
                        copyText(review.overviewMarkdown, tip: "已复制当日概览")
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(6)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("复制当日概览")
                }
            }

            if isGenerating {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在整理当天录音与手记，提炼概览...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            } else if let review = currentReview, !review.overviewMarkdown.isEmpty {
                MarkdownBlockView(source: review.overviewMarkdown)
            } else if totalDaySources > 0 {
                VStack(alignment: .leading, spacing: 10) {
                    Text("当天已有 \(dayRecordings.count) 条录音、\(dayNotes.count) 条手记，点击生成当日 AI 概览与分类总结。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button {
                        generateReview()
                    } label: {
                        Text("生成当日回顾")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AppTheme.inkForeground)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(AppTheme.ink, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            } else {
                Text("当天还没有录音或手记，可点击右上角「手记」快速记一笔。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.cardSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(AppTheme.borderSubtle, lineWidth: 0.8)
        )
    }

    // MARK: - 分类总结卡片

    @ViewBuilder
    private var categorySummaryCards: some View {
        if let review = currentReview, !review.categoryCards.isEmpty {
            ForEach(review.categoryCards) { card in
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Text(card.title)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(AppTheme.accent)
                        Text("\(card.items.count) 项")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Menu {
                            Button {
                                let formatted = card.items.enumerated()
                                    .map { "\(String(format: "%02d", $0.offset + 1)) \($0.element)" }
                                    .joined(separator: "\n")
                                copyText("\(card.title)\n\(formatted)", tip: "已复制「\(card.title)」")
                            } label: {
                                Label("复制本组要点", systemImage: "doc.on.doc")
                            }
                            Button {
                                generateReview()
                            } label: {
                                Label("重新提炼", systemImage: "arrow.clockwise")
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(6)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(card.items.enumerated()), id: \.offset) { idx, item in
                            HStack(alignment: .top, spacing: 10) {
                                Text(String(format: "%02d", idx + 1))
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(AppTheme.accent)
                                    .padding(.top, 2)
                                Text(item)
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                    .lineSpacing(3)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppTheme.cardSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(AppTheme.borderSubtle, lineWidth: 0.8)
                )
            }
        }
    }

    // MARK: - 当日手记

    @ViewBuilder
    private var journalNotesCard: some View {
        if !dayNotes.isEmpty || displayFilter == .notesOnly {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("当日手记")
                        .font(.subheadline.weight(.bold))
                    Spacer()
                    Button("+ 新建") {
                        editingNote = nil
                        noteDraft = ""
                        showNoteSheet = true
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.accent)
                    .buttonStyle(.plain)
                }

                if dayNotes.isEmpty {
                    Text("当天还没有文字手记，点击右上角「手记」记录想法或从「洞察」收藏而来。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(dayNotes) { note in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(Self.timeHMFormatter.string(from: note.updatedAt))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button {
                                    editingNote = note
                                    noteDraft = note.content
                                    showNoteSheet = true
                                } label: {
                                    Image(systemName: "pencil")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)

                                Button {
                                    modelContext.delete(note)
                                    try? modelContext.save()
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption2)
                                        .foregroundStyle(AppTheme.danger)
                                }
                                .buttonStyle(.plain)
                            }
                            Text(note.content)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .lineSpacing(3)
                                .textSelection(.enabled)
                        }
                        .padding(10)
                        .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppTheme.cardSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(AppTheme.borderSubtle, lineWidth: 0.8)
            )
        }
    }

    // MARK: - 当日录音关联入口（默认折叠，避免与「时间线」重复平铺）

    @ViewBuilder
    private var dayRecordingsCard: some View {
        if !dayRecordings.isEmpty {
            let totalDur = dayRecordings.reduce(0) { $0 + $1.duration }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showDayRecordings.toggle()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "waveform")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AppTheme.accent)
                            Text("当日录音 · \(dayRecordings.count) 条 · \(formatTime(totalDur))")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Image(systemName: showDayRecordings ? "chevron.up" : "chevron.down")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    if let onViewDayInTimeline {
                        Button {
                            onViewDayInTimeline(selectedDate)
                        } label: {
                            HStack(spacing: 3) {
                                Text("去时间线")
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(AppTheme.accent)
                        }
                        .buttonStyle(.plain)
                    }
                }

                if showDayRecordings {
                    Divider()
                    ForEach(dayRecordings) { item in
                        NavigationLink(destination: RecordingDetailView(recording: item)) {
                            HStack(spacing: 10) {
                                Text(Self.timeHMFormatter.string(from: item.createdAt))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(AppTheme.accent)
                                Text(item.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer()
                                Text(formatTime(item.duration))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppTheme.cardSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(AppTheme.borderSubtle, lineWidth: 0.8)
            )
        }
    }

    private var noteEditorSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                Text("记录到 \(Self.topDateFormatter.string(from: selectedDate))")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                TextEditor(text: $noteDraft)
                    .font(.body)
                    .padding(8)
                    .background(AppTheme.cardSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .padding()
            .background(AppTheme.pageBackground)
            .navigationTitle(editingNote == nil ? "新增手记" : "编辑手记")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { showNoteSheet = false }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        let clean = noteDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !clean.isEmpty {
                            if let existing = editingNote {
                                existing.content = clean
                                existing.updatedAt = Date()
                            } else {
                                let note = DailyJournalNote(dayKey: selectedDayKey, content: clean)
                                modelContext.insert(note)
                            }
                            try? modelContext.save()
                        }
                        showNoteSheet = false
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }

    // MARK: - 逻辑

    private func generateReview() {
        errorMessage = nil
        var recChunks: [String] = []
        for item in dayRecordings {
            if !item.analyses.isEmpty {
                let summary = item.analyses.map { "[\($0.templateRaw)] \($0.contentMarkdown)" }.joined(separator: "\n")
                recChunks.append("【\(item.title)】(\(Self.timeHMFormatter.string(from: item.createdAt)))\n\(summary)")
            } else if item.hasValidTranscript {
                let snippet = String(item.fullTranscript.prefix(2500))
                recChunks.append("【\(item.title)】(\(Self.timeHMFormatter.string(from: item.createdAt)))\n\(snippet)")
            }
        }
        let notesText = dayNotes.map { "[\(Self.timeHMFormatter.string(from: $0.createdAt))] \($0.content)" }.joined(separator: "\n\n")

        guard !recChunks.isEmpty || !notesText.isEmpty else {
            errorMessage = "当天没有可用于生成回顾的转写文本或手记。"
            return
        }

        let recPayload = String(recChunks.joined(separator: "\n\n").prefix(20_000))
        let label = Self.topDateFormatter.string(from: selectedDate)
        let snapshotCount = totalDaySources

        isGenerating = true
        Task {
            do {
                let result = try await aiService.generateDailyReview(
                    dayLabel: label,
                    recordingsText: recPayload,
                    notesText: notesText
                )
                if let existing = currentReview {
                    existing.overviewMarkdown = result.overview
                    existing.categoryCards = result.categories
                    existing.sourceCount = snapshotCount
                    existing.updatedAt = Date()
                } else {
                    let created = DailyReviewRecord(
                        dayKey: selectedDayKey,
                        overviewMarkdown: result.overview,
                        categorySummaries: result.categories,
                        sourceCount: snapshotCount
                    )
                    modelContext.insert(created)
                }
                try? modelContext.save()
            } catch {
                errorMessage = "生成回顾失败：\(error.localizedDescription)"
            }
            isGenerating = false
        }
    }

    private func copyText(_ text: String, tip: String) {
        UIPasteboard.general.string = text
        copyFeedback = tip
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if copyFeedback == tip {
                copyFeedback = nil
            }
        }
    }

    private func copyFullReviewMarkdown() {
        var md = "# \(Self.topDateFormatter.string(from: selectedDate)) 回顾\n\n"
        if let review = currentReview {
            md += "## 当日概览\n\(review.overviewMarkdown)\n\n"
            for card in review.categoryCards {
                md += "## \(card.title)\n"
                for (idx, item) in card.items.enumerated() {
                    md += "\(idx + 1). \(item)\n"
                }
                md += "\n"
            }
        }
        if !dayNotes.isEmpty {
            md += "## 当日手记\n"
            for note in dayNotes {
                md += "- \(note.content)\n"
            }
        }
        copyText(md, tip: "已复制当日完整回顾 Markdown")
    }
}
