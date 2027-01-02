import SwiftUI
import SwiftData
import PhotosUI
import UIKit

/// 全屏个人与设置中心页（由首页左上角或待机右滑呼出）：
/// 支持自定义头像与用户名、录制统计热力图（点按月份日期/每日时段可直达时间线），
/// 并在统计卡片下方整合「导入音频 / 最近删除 / 语音转文字 / AI 分析 / 自动备份 / 模型与存储」。
struct SideDrawerView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var modelManager: ModelDownloadManager
    @EnvironmentObject private var aiService: AIService
    @EnvironmentObject private var queueManager: TranscriptionQueueManager
    @EnvironmentObject private var backupService: BackupService
    @ObservedObject private var logger = AppLogger.shared

    let activeRecordings: [RecordingItem]
    let deletedCount: Int
    let onClose: () -> Void
    let onOpenTrash: () -> Void
    let onJumpToDateHour: (Date, Int?) -> Void

    @AppStorage("app_color_scheme") private var colorSchemeRaw = AppColorSchemeMode.system.rawValue
    @AppStorage("user_profile_name") private var profileName = "闻声用户"
    @AppStorage("user_profile_subtitle") private var profileSubtitle = "本地离线语音记忆库"
    @AppStorage("user_profile_avatar_icon") private var avatarIcon = "person.fill"
    @AppStorage("user_profile_avatar_file") private var avatarFileName = ""

    @State private var showProfileEditor = false
    @State private var showAIProfiles = false
    @State private var showAddProfileSheet = false
    @State private var cleanupStatus = ""
    @State private var avatarImage: UIImage?

    private var estimatedAudioMB: Double {
        activeRecordings.reduce(0) { sum, item in
            guard let url = item.audioFileURL,
                  let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.doubleValue
            else { return sum }
            return sum + size / 1_000_000
        }
    }

    private var downloadedLanguageCount: Int {
        OfflineModelID.languagePacks.filter { modelManager.isDownloaded($0) }.count
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                profileHeader
                    .padding(.top, 8)

                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 14) {
                        RecordingStatsCard(
                            recordings: activeRecordings,
                            onJumpToDateHour: onJumpToDateHour
                        )

                        appearanceCard
                        voiceToTextCard
                        aiAnalysisCard
                        backupCard
                        storageAndModelsCard
                    }
                    .padding(.bottom, queueManager.hasBottomHUD ? 120 : 32)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(AppTheme.pageBackground.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .onAppear {
                loadAvatarImage()
            }
            .onChange(of: avatarFileName) { _, _ in
                loadAvatarImage()
            }
            .sheet(isPresented: $showProfileEditor) {
                EditProfileSheet(
                    profileName: $profileName,
                    profileSubtitle: $profileSubtitle,
                    avatarIcon: $avatarIcon,
                    avatarFileName: $avatarFileName
                )
                .preferredColorScheme(AppColorSchemeMode.from(colorSchemeRaw).colorScheme)
            }
            .sheet(isPresented: $showAddProfileSheet) {
                AddAIProfileSheet { name, provider, baseURL, model, key in
                    aiService.addProfile(
                        name: name,
                        provider: provider,
                        baseURL: baseURL,
                        model: model,
                        apiKey: key
                    )
                }
                .preferredColorScheme(AppColorSchemeMode.from(colorSchemeRaw).colorScheme)
            }
        }
    }

    // MARK: - 顶部可自定义头像与用户名

    private var profileHeader: some View {
        HStack(spacing: 12) {
            Button {
                showProfileEditor = true
            } label: {
                HStack(spacing: 12) {
                    ZStack(alignment: .bottomTrailing) {
                        Group {
                            if let avatarImage {
                                Image(uiImage: avatarImage)
                                    .resizable()
                                    .scaledToFill()
                            } else {
                                ZStack {
                                    Circle()
                                        .fill(AppTheme.ink.opacity(0.08))
                                    Image(systemName: avatarIcon.isEmpty ? "person.fill" : avatarIcon)
                                        .font(.title3)
                                        .foregroundStyle(.primary)
                                }
                            }
                        }
                        .frame(width: 48, height: 48)
                        .clipShape(Circle())
                        .overlay(Circle().stroke(AppTheme.borderSubtle, lineWidth: 0.8))

                        Image(systemName: "pencil")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(AppTheme.inkForeground)
                            .frame(width: 17, height: 17)
                            .background(AppTheme.ink, in: Circle())
                            .overlay(Circle().stroke(AppTheme.pageBackground, lineWidth: 1.5))
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(profileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "闻声用户" : profileName)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(profileSubtitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "本地离线语音记忆库" : profileSubtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("自定义头像和用户名")

            Spacer()

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .background(Color.secondary.opacity(0.12), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭页面")
        }
    }

    // MARK: - 1. 外观主题（跟随系统 / 浅色 / 深色）

    private var appearanceCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader("外观主题")
            cardContainer {
                HStack(spacing: 12) {
                    Image(systemName: AppColorSchemeMode.from(colorSchemeRaw) == .dark ? "moon.fill" : "sun.max.fill")
                        .font(.body)
                        .foregroundStyle(AppTheme.accent)
                        .frame(width: 24)
                    Text("显示模式")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Picker("显示模式", selection: $colorSchemeRaw) {
                        ForEach(AppColorSchemeMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 196)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    // MARK: - 2. 语音转文字（引擎设置 + 转写耗时）

    private var voiceToTextCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader("语音转文字")
            cardContainer {
                NavigationLink(destination: VoiceToTextSettingsView(recordings: activeRecordings)) {
                    rowContent(
                        icon: "waveform.and.mic",
                        iconColor: AppTheme.accent,
                        title: "语音转文字与耗时统计",
                        trailingText: queueManager.engineType.shortTitle
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 3. AI 分析接口

    private var aiAnalysisCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader("AI 分析")
            cardContainer {
                VStack(spacing: 0) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showAIProfiles.toggle()
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "sparkles")
                                .font(.body)
                                .foregroundStyle(AppTheme.accent)
                                .frame(width: 24)
                            Text("AI 分析接口")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Spacer()
                            if let active = aiService.selectedProfile {
                                let hasKey = !aiService.apiKey(for: active.id)
                                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                Text("\(active.name) · \(hasKey ? "已配置" : "未填 Key")")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(hasKey ? AppTheme.accent : AppTheme.danger)
                                    .lineLimit(1)
                            } else {
                                Text("未配置")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Image(systemName: showAIProfiles ? "chevron.up" : "chevron.down")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 13)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if showAIProfiles {
                        Divider().padding(.leading, 14)

                        if aiService.profiles.isEmpty {
                            Text("尚未添加 AI 接口")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                        } else {
                            ForEach(aiService.profiles) { profile in
                                let isSelected = profile.id == aiService.selectedProfile?.id
                                let hasKey = !aiService.apiKey(for: profile.id)
                                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

                                HStack(spacing: 10) {
                                    Button {
                                        aiService.selectProfile(profile)
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                                .foregroundStyle(isSelected ? AppTheme.ink : Color.secondary)
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(profile.name)
                                                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                                    .foregroundStyle(.primary)
                                                Text("\(profile.provider.rawValue) · \(profile.model)")
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                            Text(hasKey ? "已存 Key" : "未填")
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(hasKey ? AppTheme.accent : Color.secondary)
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    NavigationLink(destination: AIProfileDetailView(profileID: profile.id)) {
                                        Image(systemName: "chevron.right")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                            .frame(width: 24, height: 28)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .contextMenu {
                                    Button(role: .destructive) {
                                        aiService.deleteProfile(profile)
                                    } label: {
                                        Label("删除该接口", systemImage: "trash")
                                    }
                                }

                                Divider().padding(.leading, 46)
                            }
                        }

                        Button {
                            showAddProfileSheet = true
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "plus.circle.fill")
                                    .foregroundStyle(AppTheme.accent)
                                Text("添加 AI 接口")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(AppTheme.accent)
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: - 4. 每日自动备份（文件 / iCloud）

    private var backupCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader("数据备份")
            cardContainer {
                NavigationLink(destination: BackupSettingsView()) {
                    rowContent(
                        icon: "icloud.and.arrow.up",
                        iconColor: AppTheme.accent,
                        title: "每日自动备份（文件 / iCloud）",
                        trailingText: backupService.autoDailyBackupEnabled
                            ? "\(backupService.hasCustomFolder ? "iCloud/外部" : "本地文件") · \(backupService.contentMode.rawValue)"
                            : "已关闭"
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 5. 模型与存储

    private var storageAndModelsCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader("模型与存储")
            cardContainer {
                NavigationLink(destination: OfflineModelsDetailView()) {
                    rowContent(
                        icon: "cpu",
                        iconColor: AppTheme.accent,
                        title: "离线模型管理",
                        trailingText: "已下载 \(downloadedLanguageCount) 个 · \(String(format: "%.0f", modelManager.totalModelSizeMB())) MB"
                    )
                }
                .buttonStyle(.plain)

                Divider().padding(.leading, 50)

                HStack(spacing: 12) {
                    Image(systemName: "internaldrive")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(width: 24)
                    Text("原始音频占用")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Text("\(String(format: "%.1f", estimatedAudioMB)) MB")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 13)

                Divider().padding(.leading, 50)

                Button {
                    cleanNonStarredAudio()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "sparkles.rectangle.stack")
                            .font(.body)
                            .foregroundStyle(AppTheme.danger)
                            .frame(width: 24)
                        Text("清理已转写原音频（保留文字与标星）")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AppTheme.danger)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 13)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if !cleanupStatus.isEmpty {
                    Divider().padding(.leading, 50)
                    Text(cleanupStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                }

                Divider().padding(.leading, 50)

                Button {
                    onClose()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        onOpenTrash()
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "trash")
                            .font(.body)
                            .foregroundStyle(deletedCount > 0 ? AppTheme.danger : Color.secondary)
                            .frame(width: 24)
                        Text("最近删除")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                        Spacer()
                        if deletedCount > 0 {
                            Text("\(deletedCount)")
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(AppTheme.danger.opacity(0.12), in: Capsule())
                                .foregroundStyle(AppTheme.danger)
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 13)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Divider().padding(.leading, 50)

                let issueCount = logger.entries.filter { $0.level != .info }.count
                NavigationLink(destination: LogAnalysisView()) {
                    HStack(spacing: 12) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.body)
                            .foregroundStyle(AppTheme.accent)
                            .frame(width: 24)
                        Text("日志分析与耗时诊断")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                        Spacer()
                        if issueCount > 0 {
                            Text("\(issueCount) 异常")
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(AppTheme.danger.opacity(0.12), in: Capsule())
                                .foregroundStyle(AppTheme.danger)
                        } else if !logger.telemetryRecords.isEmpty {
                            Text("\(logger.telemetryRecords.count) 次转写")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 13)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 辅助视图与逻辑

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
    }

    private func cardContainer<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            content()
        }
        .background(AppTheme.cardSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(AppTheme.borderSubtle, lineWidth: 0.8)
        )
    }

    private func rowContent(
        icon: String,
        iconColor: Color,
        title: String,
        trailingText: String?
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.body)
                .foregroundStyle(iconColor)
                .frame(width: 24)
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
            Spacer()
            if let trailingText {
                Text(trailingText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Image(systemName: "chevron.right")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .contentShape(Rectangle())
    }

    private func cleanNonStarredAudio() {
        var cleanedCount = 0
        var freedBytes: Double = 0
        for item in activeRecordings where !item.isStarred && !item.isAudioCleaned && item.hasValidTranscript {
            if let url = item.audioFileURL {
                let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.doubleValue ?? 0
                try? FileManager.default.removeItem(at: url)
                freedBytes += size
            }
            item.isAudioCleaned = true
            cleanedCount += 1
        }
        try? modelContext.save()
        if cleanedCount > 0 {
            cleanupStatus = "已清理 \(cleanedCount) 条已转写音频，释放 \(String(format: "%.1f", freedBytes / 1_000_000)) MB"
        } else {
            cleanupStatus = "没有可清理的已转写非标星音频"
        }
    }

    private func loadAvatarImage() {
        guard !avatarFileName.isEmpty,
              let url = ProfileAvatarStorage.fileURL(for: avatarFileName),
              let data = try? Data(contentsOf: url),
              let image = UIImage(data: data) else {
            avatarImage = nil
            return
        }
        avatarImage = image
    }
}

// MARK: - 头像文件存储与资料编辑弹窗

private enum ProfileAvatarStorage {
    static var directoryURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("ProfileAvatar", isDirectory: true)
    }

    static func fileURL(for fileName: String) -> URL? {
        guard !fileName.isEmpty else { return nil }
        return directoryURL.appendingPathComponent(fileName)
    }

    static func saveJPEG(from data: Data) -> String? {
        guard let image = UIImage(data: data) else { return nil }
        let resized = resizeImage(image, maxSide: 320)
        guard let jpeg = resized.jpegData(compressionQuality: 0.86) else { return nil }
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let name = "avatar_\(Int(Date().timeIntervalSince1970)).jpg"
        let dest = directoryURL.appendingPathComponent(name)
        do {
            try jpeg.write(to: dest, options: .atomic)
            return name
        } catch {
            return nil
        }
    }

    static func removeFile(_ fileName: String) {
        guard let url = fileURL(for: fileName) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private static func resizeImage(_ image: UIImage, maxSide: CGFloat) -> UIImage {
        let size = image.size
        let maxDim = max(size.width, size.height)
        guard maxDim > maxSide, maxDim > 0 else { return image }
        let scale = maxSide / maxDim
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: target)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}

private struct EditProfileSheet: View {
    @Environment(\.dismiss) private var dismiss

    @Binding var profileName: String
    @Binding var profileSubtitle: String
    @Binding var avatarIcon: String
    @Binding var avatarFileName: String

    @State private var draftName = ""
    @State private var draftSubtitle = ""
    @State private var draftIcon = "person.fill"
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var previewImage: UIImage?
    @State private var pendingImageData: Data?
    @State private var clearPhotoRequested = false

    private let presetIcons = [
        "person.fill",
        "waveform",
        "mic.fill",
        "sparkles",
        "headphones",
        "brain.head.profile",
        "book.closed.fill",
        "star.fill"
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section("头像") {
                    HStack(spacing: 16) {
                        Group {
                            if let previewImage {
                                Image(uiImage: previewImage)
                                    .resizable()
                                    .scaledToFill()
                            } else {
                                ZStack {
                                    Circle()
                                        .fill(AppTheme.ink.opacity(0.08))
                                    Image(systemName: draftIcon)
                                        .font(.title2)
                                        .foregroundStyle(.primary)
                                }
                            }
                        }
                        .frame(width: 60, height: 60)
                        .clipShape(Circle())
                        .overlay(Circle().stroke(AppTheme.borderSubtle, lineWidth: 0.8))

                        VStack(alignment: .leading, spacing: 8) {
                            PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                                Label("从相册选择照片", systemImage: "photo")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(AppTheme.accent)
                            }
                            if previewImage != nil {
                                Button("改用系统图标", role: .destructive) {
                                    previewImage = nil
                                    pendingImageData = nil
                                    clearPhotoRequested = true
                                }
                                .font(.caption)
                            }
                        }
                    }
                    .padding(.vertical, 4)

                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 10) {
                        ForEach(presetIcons, id: \.self) { icon in
                            let selected = previewImage == nil && draftIcon == icon
                            Button {
                                draftIcon = icon
                                previewImage = nil
                                pendingImageData = nil
                                clearPhotoRequested = true
                            } label: {
                                Image(systemName: icon)
                                    .font(.body)
                                    .frame(width: 44, height: 44)
                                    .background(selected ? AppTheme.ink : AppTheme.cardSurface, in: Circle())
                                    .foregroundStyle(selected ? AppTheme.inkForeground : Color.primary)
                                    .overlay(Circle().stroke(AppTheme.borderSubtle, lineWidth: 0.8))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("用户名与签名") {
                    TextField("用户名", text: $draftName)
                    TextField("副标题 / 个性签名", text: $draftSubtitle)
                }
            }
            .navigationTitle("编辑个人资料")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        saveChanges()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                draftName = profileName
                draftSubtitle = profileSubtitle
                draftIcon = avatarIcon.isEmpty ? "person.fill" : avatarIcon
                if !avatarFileName.isEmpty,
                   let url = ProfileAvatarStorage.fileURL(for: avatarFileName),
                   let data = try? Data(contentsOf: url),
                   let img = UIImage(data: data) {
                    previewImage = img
                }
            }
            .onChange(of: selectedPhotoItem) { _, item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let img = UIImage(data: data) {
                        pendingImageData = data
                        previewImage = img
                        clearPhotoRequested = false
                    }
                }
            }
        }
    }

    private func saveChanges() {
        let trimmedName = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        profileName = trimmedName.isEmpty ? "闻声用户" : trimmedName
        let trimmedSub = draftSubtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        profileSubtitle = trimmedSub.isEmpty ? "本地离线语音记忆库" : trimmedSub
        avatarIcon = draftIcon

        if let pendingImageData {
            let old = avatarFileName
            if let saved = ProfileAvatarStorage.saveJPEG(from: pendingImageData) {
                avatarFileName = saved
                if !old.isEmpty && old != saved {
                    ProfileAvatarStorage.removeFile(old)
                }
            }
        } else if clearPhotoRequested && !avatarFileName.isEmpty {
            ProfileAvatarStorage.removeFile(avatarFileName)
            avatarFileName = ""
        }
    }
}
