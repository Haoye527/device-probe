import SwiftUI
import SwiftData

struct RecordingSessionView: View {
    @Environment(\.dismiss) private var dismiss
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
            VStack(spacing: 14) {
                // Silero-VAD status pill + 分类选择
                HStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(recorder.isPaused ? Color.orange : (recorder.isVoiceDetected ? Color.green : Color.secondary))
                            .frame(width: 8, height: 8)
                        Text(recorder.isPaused
                             ? "录音已暂停"
                             : (recorder.isVoiceDetected ? "Silero-VAD：检测到人声" : "Silero-VAD：静音过滤中"))
                            .font(.caption.weight(.medium))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())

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
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                }

                if let interruption = recorder.interruptionError {
                    Text(interruption)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .padding(.horizontal)
                }

                let startBase = recorder.recordingStartDate ?? Date()
                VStack(spacing: 4) {
                    Text(preferClockTime
                         ? formatClockTime(base: startBase, offset: recorder.elapsedTime)
                         : formatTime(recorder.elapsedTime))
                        .font(.system(size: 46, weight: .light, design: .rounded).monospacedDigit())

                    Button {
                        preferClockTime.toggle()
                    } label: {
                        Text(preferClockTime
                             ? "已录 \(formatTime(recorder.elapsedTime)) · 点此切为相对时长"
                             : "开始于 \(formatClockTime(base: startBase)) · 点此切为真实时刻")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }

                // Live waveform
                HStack(alignment: .center, spacing: 3) {
                    ForEach(Array(recorder.waveformHistory.suffix(48).enumerated()), id: \.offset) { _, value in
                        Capsule()
                            .fill(Color.accentColor.gradient)
                            .frame(width: 4, height: max(5, CGFloat(value) * 52))
                    }
                }
                .frame(height: 56)
                .padding(.horizontal)

                // 实时转写预览：自适应占满剩余高度，按时间分段显示并自动滚到底部不截断
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("端侧实时预览")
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
                            .font(.subheadline)
                        }
                    }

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
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
                .padding(.horizontal)
                .onChange(of: selectedLang) { _, newLang in
                    if recorder.isRecording {
                        switchedLangMidRecording = true
                        live.start(languageCode: newLang, modelManager: modelManager)
                    }
                }

                if !recorder.liveBookmarks.isEmpty {
                    Text("已标记 \(recorder.liveBookmarks.count) 处重点时间点")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                // Controls: Bookmark + Stop + Pause/Resume
                HStack(spacing: 28) {
                    Button {
                        recorder.addBookmark()
                    } label: {
                        VStack(spacing: 6) {
                            Image(systemName: "bookmark.fill")
                                .font(.title2)
                                .frame(width: 54, height: 54)
                                .background(Color.orange.opacity(0.15), in: Circle())
                                .foregroundStyle(.orange)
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
                                .background(.red.gradient, in: Circle())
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
                                .background(Color.blue.opacity(0.15), in: Circle())
                                .foregroundStyle(.blue)
                            Text(recorder.isPaused ? "继续" : "暂停")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(isFinishing)
                }
                .padding(.bottom, 16)
            }
            .padding(.top, 8)
            .navigationTitle("录音中")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") {
                        if recorder.elapsedTime >= 1.5 || !recorder.waveformHistory.isEmpty {
                            showCancelConfirm = true
                        } else {
                            recorder.cancelRecording()
                            live.finish()
                            dismiss()
                        }
                    }
                    .disabled(isFinishing)
                }
            }
            .confirmationDialog("放弃本次录音？", isPresented: $showCancelConfirm, titleVisibility: .visible) {
                Button("放弃并删除", role: .destructive) {
                    recorder.cancelRecording()
                    live.finish()
                    dismiss()
                }
                Button("继续录音", role: .cancel) {}
            } message: {
                Text("当前已录制 \(formatTime(recorder.elapsedTime))，放弃后将不会保留音频与预览文字。")
            }
            .onAppear {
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
                    errorMessage = error.localizedDescription
                }
            }
            .alert("无法启动录音", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("确定") { dismiss() }
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private func liveRow(time: TimeInterval, text: String, isPartial: Bool) -> some View {
        let startBase = recorder.recordingStartDate ?? Date()
        let timeLabel = formatDisplayTimestamp(offset: time, createdAt: startBase, preferClock: preferClockTime)
        return HStack(alignment: .top, spacing: 8) {
            Text(timeLabel)
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(isPartial ? Color.secondary : Color.blue)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background((isPartial ? Color.secondary : Color.blue).opacity(0.12), in: Capsule())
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
            dismiss()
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

            // 若当前使用 TinyASR、未中途切换语种且录音期间已实时产出逐字稿，直接复用结果并跳过重新转写；
            // 仅当未产生实时文本（如缺模型/失败）、中途切换过语种或使用云端千问 / Apple 精转时才进入转写队列。
            if queueManager.engineType == .tinyASR, !switchedLangMidRecording, !liveResult.segments.isEmpty {
                item.segments = liveResult.segments.map {
                    TranscriptSegment(startTime: $0.startTime, endTime: $0.endTime, text: $0.text)
                }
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
            dismiss()
        }
    }
}
