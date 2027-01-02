import SwiftUI
import UIKit

/// 日志分析与性能诊断中心：
/// 1. 拆解每次转写的各阶段耗时（ASR 识别 / AI 纠错 / 压缩 / 起名）及 429 限流次数、节点分布；
/// 2. 支持一键调用已配置 AI 接口进行性能瓶颈与报错根因分析；
/// 3. 支持按分类/级别筛选、搜索及导出脱敏诊断报告。
struct LogAnalysisView: View {
    private enum FilterTab: String, CaseIterable, Identifiable {
        case all = "全部"
        case issues = "警告/错误"
        case transcription = "转写"
        case network = "网络"
        case backup = "备份"
        case ai = "AI"

        var id: String { rawValue }
    }

    @ObservedObject private var logger = AppLogger.shared
    @EnvironmentObject private var aiService: AIService

    @State private var selectedFilter: FilterTab = .all
    @State private var searchText = ""
    @State private var isAnalyzing = false
    @State private var aiDiagnosis = ""
    @State private var diagnosisError: String?
    @State private var copyTip: String?
    @State private var showClearConfirm = false

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    private var filteredEntries: [AppLogEntry] {
        logger.entries.filter { entry in
            switch selectedFilter {
            case .all:
                break
            case .issues:
                guard entry.level != .info else { return false }
            case .transcription:
                guard entry.category == .transcription else { return false }
            case .network:
                guard entry.category == .network else { return false }
            case .backup:
                guard entry.category == .backup else { return false }
            case .ai:
                guard entry.category == .ai else { return false }
            }

            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !q.isEmpty else { return true }
            return entry.message.localizedCaseInsensitiveContains(q)
                || entry.detail.localizedCaseInsensitiveContains(q)
        }
    }

    private var issueCount: Int {
        logger.entries.filter { $0.level != .info }.count
    }

    private var total429Count: Int {
        logger.telemetryRecords.reduce(0) { $0 + $1.rateLimit429Count }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                summaryKPIBar
                aiDiagnosticCard
                telemetryBreakdownCard
                logStreamCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
        .background(AppTheme.pageBackground)
        .navigationTitle("日志分析")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                ShareLink(item: logger.buildDiagnosticReport(), subject: Text("闻声运行诊断报告")) {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel("导出诊断报告")

                Button(role: .destructive) {
                    showClearConfirm = true
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(AppTheme.danger)
                }
                .accessibilityLabel("清空日志")
            }
        }
        .confirmationDialog("清空全部运行日志与耗时记录？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("确认清空", role: .destructive) {
                logger.clearAll()
                aiDiagnosis = ""
                diagnosisError = nil
            }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: - 顶部概览指标

    private var summaryKPIBar: some View {
        HStack(spacing: 8) {
            kpiTile(title: "转写记录", value: "\(logger.telemetryRecords.count) 次", color: AppTheme.accent)
            kpiTile(title: "429 限流", value: "\(total429Count) 次", color: total429Count > 0 ? AppTheme.danger : .primary)
            kpiTile(title: "警告/错误", value: "\(issueCount) 条", color: issueCount > 0 ? AppTheme.danger : .primary)
        }
    }

    private func kpiTile(title: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.subheadline.weight(.bold).monospacedDigit())
                .foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(AppTheme.cardSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(AppTheme.borderSubtle, lineWidth: 0.8)
        )
    }

    // MARK: - AI 智能瓶颈诊断

    private var aiDiagnosticCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("AI 性能与错误诊断", systemImage: "stethoscope")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.primary)
                Spacer()
                Button {
                    runAIDiagnosis()
                } label: {
                    HStack(spacing: 5) {
                        if isAnalyzing {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "sparkles")
                                .font(.caption)
                        }
                        Text(isAnalyzing ? "分析中..." : "一键分析日志")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.inkForeground)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(AppTheme.ink, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isAnalyzing || (logger.entries.isEmpty && logger.telemetryRecords.isEmpty))
            }

            if let diagnosisError {
                Text(diagnosisError)
                    .font(.caption)
                    .foregroundStyle(AppTheme.danger)
            } else if !aiDiagnosis.isEmpty {
                MarkdownBlockView(source: aiDiagnosis)
            } else {
                Text("仅提取脱敏后的阶段耗时、切片并发数、HTTP 错误码与 429 频次（不包含 API Key 与录音内容），快速定位变慢或失败根因。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(AppTheme.cardSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(AppTheme.borderSubtle, lineWidth: 0.8)
        )
    }

    // MARK: - 转写分阶段耗时拆解

    private var telemetryBreakdownCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("转写阶段耗时拆解")
                .font(.subheadline.weight(.bold))

            if logger.telemetryRecords.isEmpty {
                Text("暂无转写耗时拆解记录，完成一次录音转写后将在此展示「ASR 识别 vs AI 纠错 vs 压缩」耗时占比。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(logger.telemetryRecords.prefix(8)) { rec in
                    telemetryRow(rec)
                    if rec.id != logger.telemetryRecords.prefix(8).last?.id {
                        Divider()
                    }
                }
            }
        }
        .padding(14)
        .background(AppTheme.cardSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(AppTheme.borderSubtle, lineWidth: 0.8)
        )
    }

    private func telemetryRow(_ rec: TranscriptionTelemetryRecord) -> some View {
        let denom = max(rec.asrSeconds + rec.aiCorrectSeconds + rec.compressSeconds + rec.aiTitleSeconds, 0.1)
        let asrFrac = rec.asrSeconds / denom
        let correctFrac = rec.aiCorrectSeconds / denom
        let otherFrac = max(0, 1.0 - asrFrac - correctFrac)

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(rec.recordingTitle)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                Text(rec.succeeded ? "\(formatTime(rec.totalSeconds)) · \(String(format: "%.1fx", rec.speedMultiplier))" : "失败")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(rec.succeeded ? AppTheme.accent : AppTheme.danger)
            }

            Text("\(rec.engineName) · 音频 \(formatTime(rec.audioDuration)) · \(Self.timeFormatter.string(from: rec.timestamp))")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)

            GeometryReader { geo in
                let w = max(geo.size.width, 1)
                HStack(spacing: 2) {
                    if asrFrac > 0.01 {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(AppTheme.accent)
                            .frame(width: max(w * asrFrac, 4))
                    }
                    if correctFrac > 0.01 {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(AppTheme.danger.opacity(0.85))
                            .frame(width: max(w * correctFrac, 4))
                    }
                    if otherFrac > 0.01 {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.secondary.opacity(0.45))
                            .frame(width: max(w * otherFrac, 4))
                    }
                }
            }
            .frame(height: 7)

            HStack(spacing: 10) {
                Label("ASR \(formatTime(rec.asrSeconds))", systemImage: "circle.fill")
                    .foregroundStyle(AppTheme.accent)
                if rec.aiCorrectSeconds > 0.2 {
                    Label("AI纠错 \(formatTime(rec.aiCorrectSeconds))", systemImage: "circle.fill")
                        .foregroundStyle(AppTheme.danger)
                }
                if rec.compressSeconds > 0.2 {
                    Text("压缩 \(formatTime(rec.compressSeconds))")
                        .foregroundStyle(.secondary)
                }
                if rec.sliceCount > 0 {
                    Text("\(rec.sliceCount)片")
                        .foregroundStyle(.secondary)
                }
                if rec.rateLimit429Count > 0 {
                    Text("429:\(rec.rateLimit429Count)")
                        .foregroundStyle(AppTheme.danger)
                }
            }
            .font(.system(size: 10.5).monospacedDigit())

            if !rec.endpointSummary.isEmpty {
                Text("节点分发：\(rec.endpointSummary)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if !rec.succeeded && !rec.errorMessage.isEmpty {
                Text(rec.errorMessage)
                    .font(.caption2)
                    .foregroundStyle(AppTheme.danger)
            }
        }
        .padding(.vertical, 3)
    }

    // MARK: - 原始运行日志流

    private var logStreamCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("运行日志明细（\(filteredEntries.count)）")
                    .font(.subheadline.weight(.bold))
                Spacer()
                if let copyTip {
                    Text(copyTip)
                        .font(.caption2)
                        .foregroundStyle(AppTheme.accent)
                }
                Button {
                    UIPasteboard.general.string = logger.buildDiagnosticReport()
                    copyTip = "已复制报告"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                        copyTip = nil
                    }
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(AppTheme.accent)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("搜索错误码、节点名或事件...", text: $searchText)
                    .font(.caption)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(FilterTab.allCases) { tab in
                        let selected = selectedFilter == tab
                        Button {
                            selectedFilter = tab
                        } label: {
                            Text(tab.rawValue)
                                .font(.caption2.weight(selected ? .semibold : .regular))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(selected ? AppTheme.ink : Color(.tertiarySystemGroupedBackground), in: Capsule())
                                .foregroundStyle(selected ? AppTheme.inkForeground : .primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if filteredEntries.isEmpty {
                Text("暂无匹配的运行日志")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(filteredEntries.prefix(150)) { entry in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(entry.level.rawValue)
                                    .font(.system(size: 10, weight: .semibold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(levelColor(entry.level).opacity(0.14), in: Capsule())
                                    .foregroundStyle(levelColor(entry.level))

                                Text(entry.category.rawValue)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.secondary)

                                Spacer()

                                Text(Self.timeFormatter.string(from: entry.timestamp))
                                    .font(.system(size: 10).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Text(entry.message)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                            if !entry.detail.isEmpty {
                                Text(entry.detail)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
            }
        }
        .padding(14)
        .background(AppTheme.cardSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(AppTheme.borderSubtle, lineWidth: 0.8)
        )
    }

    private func levelColor(_ level: AppLogLevel) -> Color {
        switch level {
        case .info: return AppTheme.accent
        case .warning: return AppTheme.danger.opacity(0.85)
        case .error: return AppTheme.danger
        }
    }

    private func runAIDiagnosis() {
        let report = logger.buildDiagnosticReport(limitLogs: 80)
        isAnalyzing = true
        diagnosisError = nil
        Task {
            do {
                let system = """
                你是移动语音客户端「闻声」的性能与稳定性诊断专家。请根据用户提供的脱敏运行日志与分阶段转写耗时拆解：
                1. 用 1-2 句直指最主要的耗时瓶颈或报错原因（例如：AI 纠错串行批处理耗时过长、千问 Flash 切片遇到 429 限流降速、或 2 小时录音更适合 Filetrans 等）；
                2. 列出具体的数据依据（哪个阶段占比最高、429 次数、节点分布）；
                3. 给出 2-4 条可立即执行的设置调整或工程优化建议。使用简洁 Markdown 输出。
                """
                aiDiagnosis = try await aiService.sendPrompt(system: system, user: report)
            } catch {
                diagnosisError = "AI 诊断失败：\(error.localizedDescription)"
            }
            isAnalyzing = false
        }
    }
}
