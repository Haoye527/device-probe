import SwiftUI
import SwiftData

/// 独立「录音」标签页（首页）：支持左上角呼出左侧抽屉、待机语种/分类预设、实时预览、重点标记与完成保存。
struct RecordingSessionView: View {
    var onOpenDrawer: (() -> Void)? = nil
    var onRecordingCompleted: (() -> Void)? = nil

    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var recorder: AudioRecorderService
    @EnvironmentObject private var modelManager: ModelDownloadManager
    @EnvironmentObject private var queueManager: TranscriptionQueueManager

    @AppStorage("default_asr_language") private var selectedLang = "zh-Hans"
    @AppStorage("prefer_clock_time") private var preferClockTime = true
    @State private var selectedCategory = "未分类"
    @State private var errorMessage: String?
    @State private var isFinishing = false
    @State private var showCancelConfirm = false
    @State private var switchedLangMidRecording = false
    @StateObject private var live = LiveTranscriptionService()

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                headerBar

                // 状态与分类选择胶囊
                HStack(spacing: 8) {
                    HStack(spacing: 7) {
                        Circle()
                            .fill(
                                !recorder.isRecording
                                ? AppTheme.accent
                                : (recorder.isPaused ? Color.secondary : (recorder.isVoiceDetected ? AppTheme.accent : Color.secondary))
                            )
                            .frame(width: 8, height: 8)
                        Text(
                            !recorder.isRecording
                            ? (queueManager.engineType == .tinyASR ? "离线 VAD 就绪" : "\(queueManager.engineType.shortTitle) 就绪")
                            : (recorder.isPaused
                               ? "录音已暂停"
                               : (recorder.isVoiceDetected ? "检测到人声" : "静音过滤中"))
                        )
                        .font(.caption.weight(.medium))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(AppTheme.cardSurface, in: Capsule())

                    Menu {
                        ForEach(RecordingCategory.presets, id: \.self) { cat in
                            Button {
                                selectedCategory = cat
                            } label: {
                                Label(cat, systemImage: selectedCategory == cat ? "checkmark" : "folder")
                            }
                        }
                    } label: {
                        Label(selectedCategory, systemImage: "folder")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(AppTheme.cardSurface, in: Capsule())
                    }
                }

                if let interruption = recorder.interruptionError {
                    Text(interruption)
                        .font(.caption)
                        .foregroundStyle(AppTheme.danger)
                        .padding(.horizontal)
                }

                let startBase = recorder.recordingStartDate ?? Date()
                VStack(spacing: 4) {
                    if recorder.isRecording {
                        Text(preferClockTime
                             ? formatClockTime(base: startBase, offset: recorder.elapsedTime)
                             : formatTime(recorder.elapsedTime))
                            .font(.system(size: 46, weight: .light, design: .rounded).monospacedDigit())

                        Button {
                            preferClockTime.toggle()
                        } label: {
                            Text(preferClockTime
                                 ? "已录 \(formatTime(recorder.elapsedTime)) · 切为相对时长"
                                 : "开始于 \(formatClockTime(base: startBase)) · 切为真实时刻")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    } else {
                        TimelineView(.periodic(from: .now, by: 1.0)) { timeline in
                            Text(preferClockTime ? formatClockTime(base: timeline.date, offset: 0) : "00:00")
                                .font(.system(size: 46, weight: .light, design: .rounded).monospacedDigit())
                        }
                        Button {
                            preferClockTime.toggle()
                        } label: {
                            Text(preferClockTime ? "真实现场时刻 · 点此切为计时" : "点击下方红色按钮开始录音")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }

                // Live / Idle waveform
                HStack(alignment: .center, spacing: 3) {
                    if recorder.isRecording && !recorder.waveformHistory.isEmpty {
                        ForEach(Array(recorder.waveformHistory.suffix(48).enumerated()), id: \.offset) { _, value in
                            Capsule()
                                .fill(AppTheme.accent)
                                .frame(width: 4, height: max(5, CGFloat(value) * 52))
                        }
                    } else {
                        ForEach(0..<36, id: \.self) { _ in
                            Capsule()
                                .fill(Color.secondary.opacity(0.24))
                                .frame(width: 4, height: 6)
                        }
                    }
                }
                .frame(height: 54)
                .padding(.horizontal)

                // 实时转写预览卡片
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(recorder.isRecording ? "实时语音预览" : "识别语种与模式")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Menu {
                            Button {
                                selectedLang = "auto"
                            } label: {
                                Label("自动识别（TinyLID）", systemImage: selectedLang == "auto" ? "checkmark" : "waveform")
                            }
                            Divider()
                            ForEach(OfflineModelID.allLanguages) { lang in
                                Button {
                                    selectedLang = lang.code
                                } label: {
                                    Label("\(lang.name)（\(lang.code)）",
                                          systemImage: selectedLang == lang.code ? "checkmark" : "character.bubble")
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(selectedLang == "auto" ? "自动识别" : OfflineModelID.languageName(forCode: selectedLang))
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption2)
                            }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AppTheme.accent)
                        }
                    }

                    if recorder.isRecording {
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 10) {
                                    if live.segments.isEmpty && live.partialSegment == nil {
                                        Text(live.statusText.isEmpty ? "正在聆听…" : live.statusText)
                                            .font(.body)
                                            .foregroundStyle(.secondary)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    } else {
                                        ForEach(live.segments) { seg in
                                            liveRow(time: seg.startTime, text: seg.text, isPartial: false)
                                        }
                                        if let partial = live.partialSegment {
                                            liveRow(time: partial.startTime, text: partial.text, isPartial: true)
                                        }
                                    }
                                    Color.clear
                                        .frame(height: 1)
                                        .id("live_bottom")
                                }
                                .padding(.vertical, 2)
                            }
                            .onChange(of: live.segments) { _, _ in
                                withAnimation(.easeOut(duration: 0.2)) {
                                    proxy.scrollTo("live_bottom", anchor: .bottom)
                                }
                            }
                            .onChange(of: live.partialSegment) { _, _ in
                                withAnimation(.easeOut(duration: 0.15)) {
                                    proxy.scrollTo("live_bottom", anchor: .bottom)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("支持息屏持续录音、来电自动暂停恢复、途中打点标记重点，录完由 AI 自动起名归档。")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Text("当前转写引擎：\(queueManager.engineType.rawValue)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: recorder.isRecording ? .infinity : nil)
                .background(AppTheme.cardSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .padding(.horizontal)
                .onChange(of: selectedLang) { _, newLang in
                    if recorder.isRecording {
                        switchedLangMidRecording = true
                        live.start(languageCode: newLang, modelManager: modelManager)
                    }
                }

                if !recorder.isRecording {
                    Spacer(minLength: 12)
                }

                if recorder.isRecording && !recorder.liveBookmarks.isEmpty {
                    Text("已标记 \(recorder.liveBookmarks.count) 处重点时间点")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(AppTheme.accent)
                }

                // 底部操作按钮区
                Group {
                    if recorder.isRecording {
                        HStack(spacing: 28) {
                            Button {
                                recorder.addBookmark()
                            } label: {
                                VStack(spacing: 6) {
                                    Image(systemName: "bookmark.fill")
                                        .font(.title2)
                                        .frame(width: 54, height: 54)
                                        .background(AppTheme.ink.opacity(0.08), in: Circle())
                                        .foregroundStyle(AppTheme.ink)
                                    Text("标记重点")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .disabled(isFinishing)

                            Button {
                                finishRecording()
                            } label: {
                                VStack(spacing: 6) {
                                    Image(systemName: "stop.fill")
                                        .font(.title)
                                        .frame(width: 70, height: 70)
                                        .background(AppTheme.danger, in: Circle())
                                        .foregroundStyle(.white)
                                    Text(isFinishing
                                         ? "收尾中..."
                                         : (queueManager.engineType == .tinyASR && !switchedLangMidRecording && !live.segments.isEmpty ? "完成保存" : "结束并转写"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .disabled(isFinishing)

                            Button {
                                if recorder.isPaused {
                                    recorder.resumeRecording()
                                } else {
                                    recorder.pauseRecording()
                                }
                            } label: {
                                VStack(spacing: 6) {
                                    Image(systemName: recorder.isPaused ? "play.fill" : "pause.fill")
                                        .font(.title2)
                                        .frame(width: 54, height: 54)
                                        .background(AppTheme.accent.opacity(0.14), in: Circle())
                                        .foregroundStyle(AppTheme.accent)
                                    Text(recorder.isPaused ? "继续" : "暂停")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .disabled(isFinishing)
                        }
                    } else {
                        Button {
                            beginRecording()
                        } label: {
                            VStack(spacing: 6) {
                                Image(systemName: "mic.fill")
                                    .font(.title)
                                    .frame(width: 72, height: 72)
                                    .background(AppTheme.danger, in: Circle())
                                    .foregroundStyle(.white)
                                    .shadow(color: AppTheme.danger.opacity(0.30), radius: 10, y: 4)
                                Text("开始录音")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.bottom, queueManager.hasBottomHUD ? 80 : 14)
            }
            .background(AppTheme.pageBackground)
            .toolbar(.hidden, for: .navigationBar)
            .confirmationDialog("放弃本次录音？", isPresented: $showCancelConfirm, titleVisibility: .visible) {
                Button("放弃并删除", role: .destructive) {
                    cancelActiveRecording()
                }
                Button("继续录音", role: .cancel) {}
            } message: {
                Text("当前已录制 \(formatTime(recorder.elapsedTime))，放弃后将不会保留音频与预览文字。")
            }
            .alert("无法启动录音", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("确定", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 10) {
            if !recorder.isRecording, let onOpenDrawer {
                Button(action: onOpenDrawer) {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 36, height: 36)
                        .background(AppTheme.cardSurface, in: Circle())
                        .overlay(Circle().stroke(AppTheme.borderSubtle, lineWidth: 0.8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("打开左侧菜单")
            }

            Text(recorder.isRecording ? "录音中" : "录音")
                .font(.system(size: 30, weight: .bold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer(minLength: 8)

            if recorder.isRecording {
                Button {
                    if recorder.elapsedTime >= 1.5 || !recorder.waveformHistory.isEmpty {
                        showCancelConfirm = true
                    } else {
                        cancelActiveRecording()
                    }
                } label: {
                    Text("取消")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppTheme.danger)
                        .padding(.horizontal, 14)
                        .frame(height: 34)
                        .background(AppTheme.cardSurface, in: Capsule())
                        .overlay(Capsule().stroke(AppTheme.borderSubtle, lineWidth: 0.8))
                }
                .buttonStyle(.plain)
                .disabled(isFinishing)
            } else {
                Menu {
                    ForEach(ASREngineType.allCases) { eng in
                        Button {
                            queueManager.engineType = eng
                        } label: {
                            Label(eng.rawValue, systemImage: queueManager.engineType == eng ? "checkmark" : "waveform")
                        }
                    }
                    if let onOpenDrawer {
                        Divider()
                        Button {
                            onOpenDrawer()
                        } label: {
                            Label("引擎参数与设置中心", systemImage: "gearshape")
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(queueManager.engineType.shortTitle)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(AppTheme.cardSurface, in: Capsule())
                    .overlay(Capsule().stroke(AppTheme.borderSubtle, lineWidth: 0.8))
                }
            }
        }
        .frame(minHeight: 40)
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 4)
    }

    private func beginRecording() {
        switchedLangMidRecording = false
        if selectedLang != "auto",
           let pack = OfflineModelID.pack(forLanguageCode: selectedLang),
           !modelManager.isDownloaded(pack),
           modelManager.isDownloaded(.lid) {
            selectedLang = "auto"
        }
        live.start(languageCode: selectedLang, modelManager: modelManager)
        let liveService = live
        recorder.onPCM16k = { [weak liveService] samples in
            liveService?.feed(samples)
        }
        do {
            try recorder.startRecording()
        } catch {
            live.finish()
            errorMessage = error.localizedDescription
        }
    }

    private func cancelActiveRecording() {
        recorder.cancelRecording()
        live.finish()
        switchedLangMidRecording = false
    }

    private func liveRow(time: TimeInterval, text: String, isPartial: Bool) -> some View {
        let startBase = recorder.recordingStartDate ?? Date()
        let timeLabel = formatDisplayTimestamp(offset: time, createdAt: startBase, preferClock: preferClockTime)
        return HStack(alignment: .top, spacing: 8) {
            Text(timeLabel)
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(isPartial ? Color.secondary : AppTheme.accent)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background((isPartial ? Color.secondary : AppTheme.accent).opacity(0.12), in: Capsule())
                .padding(.top, 2)

            Text(text)
                .font(.body)
                .foregroundStyle(isPartial ? Color.secondary : Color.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func finishRecording() {
        guard !isFinishing else { return }
        isFinishing = true
        guard let result = recorder.stopRecording() else {
            live.finish()
            isFinishing = false
            return
        }
        Task {
            let liveResult = await live.finishAndWait()
            let formatter = DateFormatter()
            formatter.dateFormat = "MM月dd日 HH:mm 录音"
            let item = RecordingItem(
                title: formatter.string(from: result.startedAt),
                createdAt: result.startedAt,
                duration: result.duration,
                audioFileName: result.fileName,
                languageCode: selectedLang == "auto" ? (liveResult.detectedLanguage ?? "auto") : selectedLang,
                category: selectedCategory
            )
            item.waveformSamples = result.waveform
            item.bookmarks = result.bookmarks.map { BookmarkMarker(timestamp: $0) }

            if queueManager.engineType == .tinyASR, !switchedLangMidRecording, !liveResult.segments.isEmpty {
                item.segments = liveResult.segments.map {
                    TranscriptSegment(startTime: $0.startTime, endTime: $0.endTime, text: $0.text)
                }
                item.transcriptionEngineName = "TinyASR 实时"
                item.transcriptionStatus = .completed
                item.refreshPreviewSnippet()
                modelContext.insert(item)
                try? modelContext.save()
                queueManager.finalizeLiveTranscript(item: item)
            } else {
                if !liveResult.segments.isEmpty {
                    item.previewSnippet = liveResult.segments.first?.text ?? ""
                }
                modelContext.insert(item)
                try? modelContext.save()
                queueManager.enqueue(item: item, modelManager: modelManager)
            }
            switchedLangMidRecording = false
            isFinishing = false
            onRecordingCompleted?()
        }
    }
}
