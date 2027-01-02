import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct MainTabView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var recorder: AudioRecorderService
    @EnvironmentObject private var queueManager: TranscriptionQueueManager
    @EnvironmentObject private var modelManager: ModelDownloadManager
    @EnvironmentObject private var aiService: AIService
    @Query(sort: \RecordingItem.createdAt, order: .reverse) private var allRecordings: [RecordingItem]

    @State private var selectedTab = 0
    @State private var showDrawer = false
    @State private var showDrawerImporter = false
    @State private var showTrashSheet = false
    @State private var externalImportError: String?

    private var activeRecordings: [RecordingItem] {
        allRecordings.filter { !$0.isDeleted }
    }

    private var deletedCount: Int {
        allRecordings.filter { $0.isDeleted }.count
    }

    var body: some View {
        ZStack(alignment: .leading) {
            ZStack(alignment: .bottom) {
                TabView(selection: $selectedTab) {
                    RecordingSessionView(
                        onOpenDrawer: {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                showDrawer = true
                            }
                        },
                        onRecordingCompleted: {
                            selectedTab = 1
                        }
                    )
                    .tabItem { Label("录音", systemImage: "mic.fill") }
                    .tag(0)

                    RecordingsListView()
                        .tabItem { Label("时间线", systemImage: "calendar.day.timeline.left") }
                        .tag(1)

                    ReviewView()
                        .tabItem { Label("回顾", systemImage: "text.book.closed") }
                        .tag(2)

                    InsightsView()
                        .tabItem { Label("洞察", systemImage: "sparkles") }
                        .tag(3)

                    SettingsView()
                        .tabItem { Label("设置", systemImage: "gearshape") }
                        .tag(4)
                }
                .tint(AppTheme.ink)
                .gesture(
                    DragGesture(minimumDistance: 24, coordinateSpace: .local)
                        .onEnded { value in
                            guard selectedTab == 0,
                                  !recorder.isRecording,
                                  !showDrawer,
                                  value.startLocation.x < 48,
                                  value.translation.width > 56,
                                  abs(value.translation.height) < 60 else { return }
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                showDrawer = true
                            }
                        }
                )

                // 统一底部 HUD 槽位：在 TabBar 之上展示后台转写进度条与失败直达提示，避免被悬浮栏遮挡
                if queueManager.hasBottomHUD {
                    VStack(spacing: 8) {
                        if let banner = queueManager.latestFailureBanner {
                            TranscriptionFailureBannerView(
                                banner: banner,
                                onRetry: {
                                    if let item = allRecordings.first(where: { $0.id == banner.recordingID }) {
                                        queueManager.enqueue(item: item, modelManager: modelManager)
                                    } else {
                                        queueManager.dismissFailureBanner()
                                    }
                                },
                                onOpenSettings: {
                                    queueManager.dismissFailureBanner()
                                    selectedTab = 4
                                },
                                onDismiss: {
                                    queueManager.dismissFailureBanner()
                                }
                            )
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }

                        if queueManager.isBusy {
                            MiniTranscriptionBar()
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 62)
                }
            }

            // 覆盖式左侧抽屉（不右推主界面，绝不裁切右侧内容）
            if showDrawer {
                Color.black.opacity(0.32)
                    .ignoresSafeArea()
                    .onTapGesture {
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.9)) {
                            showDrawer = false
                        }
                    }
                    .transition(.opacity)
                    .zIndex(1)

                GeometryReader { geo in
                    let drawerWidth = min(geo.size.width * 0.78, 326)
                    SideDrawerView(
                        activeRecordings: activeRecordings,
                        deletedCount: deletedCount,
                        onClose: {
                            withAnimation(.spring(response: 0.26, dampingFraction: 0.9)) {
                                showDrawer = false
                            }
                        },
                        onImportAudio: {
                            showDrawerImporter = true
                        },
                        onOpenTrash: {
                            showTrashSheet = true
                        }
                    )
                    .frame(width: drawerWidth)
                    .shadow(color: .black.opacity(0.18), radius: 14, x: 4)
                    .gesture(
                        DragGesture(minimumDistance: 20)
                            .onEnded { value in
                                if value.translation.width < -48 {
                                    withAnimation(.spring(response: 0.26, dampingFraction: 0.9)) {
                                        showDrawer = false
                                    }
                                }
                            }
                    )
                }
                .transition(.move(edge: .leading))
                .zIndex(2)
            }
        }
        .onAppear {
            queueManager.aiService = aiService
        }
        .fileImporter(
            isPresented: $showDrawerImporter,
            allowedContentTypes: [.audio, .mpeg4Audio, .mp3, .wav, .aiff, .movie],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                selectedTab = 1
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
            case .failure(let error):
                externalImportError = error.localizedDescription
            }
        }
        .sheet(isPresented: $showTrashSheet) {
            TrashView()
        }
        .onOpenURL { url in
            selectedTab = 1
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
        .alert("导入失败", isPresented: Binding(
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
                .foregroundStyle(queueManager.missingModel != nil ? AppTheme.danger : AppTheme.accent)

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
                        .tint(AppTheme.accent)
                }
            }

            Spacer()

            if let missing = queueManager.missingModel {
                Button("下载 \(String(format: "%.0fMB", missing.sizeMB))") {
                    queueManager.downloadMissingAndResume(modelManager: modelManager)
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.ink)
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
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(AppTheme.borderSubtle, lineWidth: 0.8)
        )
        .shadow(color: .black.opacity(0.10), radius: 8, y: 4)
    }
}

struct TranscriptionFailureBannerView: View {
    let banner: TranscriptionFailureBanner
    let onRetry: () -> Void
    let onOpenSettings: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.body)
                .foregroundStyle(AppTheme.danger)

            VStack(alignment: .leading, spacing: 2) {
                Text("转写失败：\(banner.title)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(banner.message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 4)

            Button("重试", action: onRetry)
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(AppTheme.ink, in: Capsule())
                .foregroundStyle(AppTheme.inkForeground)
                .buttonStyle(.plain)

            Button("去设置", action: onOpenSettings)
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(AppTheme.accent.opacity(0.14), in: Capsule())
                .foregroundStyle(AppTheme.accent)
                .buttonStyle(.plain)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(4)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(AppTheme.danger.opacity(0.35), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.10), radius: 8, y: 4)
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

/// 统一的主 Tab 顶部紧凑标题栏：大标题与右侧按钮同一水平基线，避免系统导航栏顶部多余留白。
struct PrimaryTabHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder let trailing: () -> Trailing

    init(title: String, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.title = title
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(title)
                .font(.system(size: 30, weight: .bold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 8)
            trailing()
        }
        .frame(minHeight: 40)
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 8)
    }
}

extension PrimaryTabHeader where Trailing == EmptyView {
    init(title: String) {
        self.init(title: title) { EmptyView() }
    }
}
