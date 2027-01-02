import SwiftUI
import SwiftData

/// 极简设置页：一级页面只保留高频切换与核心开关，千问配置、离线模型列表、AI 接口编辑收敛进二级页。
struct SettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var modelManager: ModelDownloadManager
    @EnvironmentObject private var aiService: AIService
    @EnvironmentObject private var queueManager: TranscriptionQueueManager
    @Query private var recordings: [RecordingItem]

    @State private var cleanupStatus = ""
    @State private var showAddProfileSheet = false
    @State private var qwenHasKey = !QwenASREngine.readAPIKey().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

    private var estimatedAudioMB: Double {
        recordings.reduce(0) { sum, item in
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
            VStack(spacing: 0) {
                PrimaryTabHeader(title: "设置")

                Form {
                    recognitionSection
                    aiProfilesSection
                    storageAndModelsSection

                    Section {
                        Color.clear
                            .frame(height: queueManager.hasBottomHUD ? 148 : 84)
                            .listRowBackground(Color.clear)
                    }
                }
                .contentMargins(.top, 4, for: .scrollContent)
            }
            .background(AppTheme.pageBackground)
            .toolbar(.hidden, for: .navigationBar)
            .onAppear {
                qwenHasKey = !QwenASREngine.readAPIKey().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
            }
        }
    }

    // MARK: - 1. 语音识别

    private var recognitionSection: some View {
        Section("语音识别") {
            Picker("转写引擎", selection: $queueManager.engineType) {
                ForEach(ASREngineType.allCases) { engine in
                    Text(engine.rawValue).tag(engine)
                }
            }

            if queueManager.engineType == .qwenASR {
                NavigationLink(destination: QwenASRSettingsView(onKeyChanged: { hasKey in
                    qwenHasKey = hasKey
                })) {
                    HStack {
                        Text("千问 API 配置")
                        Spacer()
                        Text(qwenHasKey ? "已配置" : "未填 Key")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(qwenHasKey ? AppTheme.accent : AppTheme.danger)
                    }
                }
                Toggle("说话人分离", isOn: $queueManager.qwenEnableDiarization)
            } else if queueManager.engineType == .tinyASR {
                Toggle("高精度搜索（Beam = 8）", isOn: $queueManager.highAccuracyBeam)
            }

            Toggle("转写后自动 AI 纠错", isOn: $queueManager.autoAICorrect)
        }
    }

    // MARK: - 2. AI 分析接口

    private var aiProfilesSection: some View {
        Section("AI 分析接口") {
            if aiService.profiles.isEmpty {
                Text("尚未添加 AI 接口")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(aiService.profiles) { profile in
                    let isSelected = profile.id == aiService.selectedProfile?.id
                    let hasKey = !aiService.apiKey(for: profile.id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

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
                            EmptyView()
                        }
                        .frame(width: 22)
                    }
                }
                .onDelete { indexSet in
                    for idx in indexSet {
                        aiService.deleteProfile(aiService.profiles[idx])
                    }
                }
            }

            Button {
                showAddProfileSheet = true
            } label: {
                Label("添加 AI 接口", systemImage: "plus.circle.fill")
                    .foregroundStyle(AppTheme.accent)
            }
        }
    }

    // MARK: - 3. 离线模型与存储

    private var storageAndModelsSection: some View {
        Section("模型与存储") {
            NavigationLink(destination: OfflineModelsDetailView()) {
                HStack {
                    Text("离线模型管理")
                    Spacer()
                    Text("已下载 \(downloadedLanguageCount) 个 · \(String(format: "%.0f", modelManager.totalModelSizeMB())) MB")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            HStack {
                Text("原始音频占用")
                Spacer()
                Text("\(String(format: "%.1f", estimatedAudioMB)) MB")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Button("清理已转写原音频（保留文字与标星）", role: .destructive) {
                cleanNonStarredAudio()
            }
            .foregroundStyle(AppTheme.danger)

            if !cleanupStatus.isEmpty {
                Text(cleanupStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func cleanNonStarredAudio() {
        var cleanedCount = 0
        var freedBytes: Double = 0
        for item in recordings where !item.isStarred && !item.isAudioCleaned && item.hasValidTranscript {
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
}

// MARK: - 二级子页：千问 API 配置

private struct QwenASRSettingsView: View {
    @EnvironmentObject private var queueManager: TranscriptionQueueManager
    var onKeyChanged: (Bool) -> Void

    @State private var apiKey = QwenASREngine.readAPIKey()
    @State private var showPlain = false
    @State private var testStatus = ""
    @State private var showAdvanced = false

    var body: some View {
        Form {
            Section("DashScope 凭证") {
                HStack {
                    Text("区域预设")
                    Spacer()
                    Button("北京") {
                        queueManager.qwenBaseURL = "https://dashscope.aliyuncs.com/api/v1"
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    Button("新加坡") {
                        queueManager.qwenBaseURL = "https://dashscope-intl.aliyuncs.com/api/v1"
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                TextField("Base URL", text: $queueManager.qwenBaseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)

                HStack {
                    Group {
                        if showPlain {
                            TextField("DashScope API Key", text: $apiKey)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        } else {
                            SecureField("DashScope API Key", text: $apiKey)
                        }
                    }
                    .onChange(of: apiKey) { _, val in
                        QwenASREngine.saveAPIKey(val)
                        onKeyChanged(!val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    Button {
                        showPlain.toggle()
                    } label: {
                        Image(systemName: showPlain ? "eye.slash" : "eye")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                }

                Button("测试千问连通性") {
                    QwenASREngine.saveAPIKey(apiKey)
                    testStatus = "正在测试..."
                    Task {
                        do {
                            try await QwenASREngine.shared.testConnectivity(
                                baseURL: queueManager.qwenBaseURL,
                                apiKey: apiKey,
                                model: queueManager.qwenFlashModel
                            )
                            testStatus = "连接与鉴权正常"
                        } catch {
                            testStatus = "失败：\(error.localizedDescription)"
                        }
                    }
                }
                .foregroundStyle(AppTheme.accent)

                if !testStatus.isEmpty {
                    Text(testStatus)
                        .font(.caption)
                        .foregroundStyle(testStatus.hasPrefix("失败") ? AppTheme.danger : AppTheme.accent)
                }
            }

            Section {
                Toggle("开启 ITN（数字与标点规范化）", isOn: $queueManager.qwenEnableITN)
                Toggle("开启说话人分离（长音频）", isOn: $queueManager.qwenEnableDiarization)

                DisclosureGroup("模型名称高级设置", isExpanded: $showAdvanced) {
                    TextField("Flash 模型（≤3分钟）", text: $queueManager.qwenFlashModel)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Filetrans 模型（>3分钟）", text: $queueManager.qwenFiletransModel)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }
        }
        .navigationTitle("千问 API 配置")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 二级子页：AI 接口编辑与测试

private struct AIProfileDetailView: View {
    @EnvironmentObject private var aiService: AIService
    let profileID: UUID

    @State private var apiKey = ""
    @State private var showPlain = false
    @State private var testStatus = ""
    @State private var isTesting = false

    private var profile: AIProfile? {
        aiService.profiles.first { $0.id == profileID }
    }

    var body: some View {
        Form {
            if let profile {
                Section("接口参数") {
                    TextField("接口名称", text: binding(\.name, fallback: profile.name))
                    if profile.provider != .gemini {
                        TextField("Base URL", text: binding(\.baseURL, fallback: profile.baseURL))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }
                    TextField("模型名称", text: binding(\.model, fallback: profile.model))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    HStack {
                        Group {
                            if showPlain {
                                TextField("API Key", text: $apiKey)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                            } else {
                                SecureField("API Key", text: $apiKey)
                            }
                        }
                        .onChange(of: apiKey) { _, val in
                            aiService.setAPIKey(val, for: profileID)
                        }

                        Button {
                            showPlain.toggle()
                        } label: {
                            Image(systemName: showPlain ? "eye.slash" : "eye")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                }

                Section {
                    Button {
                        aiService.setAPIKey(apiKey, for: profileID)
                        isTesting = true
                        testStatus = "正在测试..."
                        Task {
                            do {
                                try await aiService.testProfile(profile)
                                testStatus = "连接成功"
                            } catch {
                                testStatus = "失败：\(error.localizedDescription)"
                            }
                            isTesting = false
                        }
                    } label: {
                        HStack {
                            Text("测试接口连通性")
                            Spacer()
                            if isTesting { ProgressView().controlSize(.small) }
                        }
                    }
                    .foregroundStyle(AppTheme.accent)
                    .disabled(isTesting)

                    if !testStatus.isEmpty {
                        Text(testStatus)
                            .font(.caption)
                            .foregroundStyle(testStatus.hasPrefix("失败") ? AppTheme.danger : AppTheme.accent)
                    }
                }
            }
        }
        .navigationTitle(profile?.name ?? "接口详情")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            apiKey = aiService.apiKey(for: profileID)
        }
    }

    private func binding(_ keyPath: WritableKeyPath<AIProfile, String>, fallback: String) -> Binding<String> {
        Binding(
            get: { aiService.profiles.first(where: { $0.id == profileID })?[keyPath: keyPath] ?? fallback },
            set: { newValue in
                guard var current = aiService.profiles.first(where: { $0.id == profileID }) else { return }
                current[keyPath: keyPath] = newValue
                aiService.updateProfile(current)
            }
        )
    }
}

// MARK: - 二级子页：离线模型管理

private struct OfflineModelsDetailView: View {
    @EnvironmentObject private var modelManager: ModelDownloadManager
    @State private var modelSearch = ""
    @State private var showUndownloaded = true

    private var activeLanguagePacks: [OfflineModelID] {
        OfflineModelID.languagePacks.filter {
            modelManager.isDownloaded($0) || modelManager.downloadingProgress[$0] != nil
        }
    }

    private var undownloadedLanguagePacks: [OfflineModelID] {
        let base = OfflineModelID.languagePacks.filter {
            !modelManager.isDownloaded($0) && modelManager.downloadingProgress[$0] == nil
        }
        let q = modelSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return base }
        return base.filter { pack in
            pack.title.localizedCaseInsensitiveContains(q)
                || pack.languages.contains {
                    $0.name.localizedCaseInsensitiveContains(q)
                        || $0.code.localizedCaseInsensitiveContains(q)
                }
        }
    }

    var body: some View {
        Form {
            Section("基础组件") {
                Toggle("国内镜像加速 (hf-mirror)", isOn: $modelManager.useMirror)
                modelRow(.vad)
                modelRow(.lid)
            }

            Section("已下载语言模型") {
                if activeLanguagePacks.isEmpty {
                    Text("尚未下载语言模型")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(activeLanguagePacks) { modelRow($0) }
                }
            }

            let remaining = OfflineModelID.languagePacks.count - activeLanguagePacks.count
            if remaining > 0 {
                Section {
                    DisclosureGroup("按需下载更多语言（\(remaining) 个）", isExpanded: $showUndownloaded) {
                        TextField("搜索语种（如 英语、日语、粤语）", text: $modelSearch)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        ForEach(undownloadedLanguagePacks) { modelRow($0) }
                    }
                }
            }

            if let err = modelManager.lastError {
                Section {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(AppTheme.danger)
                }
            }
        }
        .navigationTitle("离线模型管理")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func modelRow(_ model: OfflineModelID) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.title)
                    .font(.subheadline)
                Text(model.languages.isEmpty
                     ? "\(String(format: "%.1f", model.sizeMB)) MB"
                     : "\(model.languages.map { $0.name }.joined(separator: "、")) · \(String(format: "%.1f", model.sizeMB)) MB")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if modelManager.isDownloaded(model) {
                Text("已下载")
                    .font(.caption)
                    .foregroundStyle(AppTheme.accent)
                Button(role: .destructive) {
                    modelManager.delete(model)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.bordered)
                .tint(AppTheme.danger)
                .controlSize(.small)
            } else if let prog = modelManager.downloadingProgress[model] {
                ProgressView(value: prog)
                    .frame(width: 56)
                Text("\(Int(prog * 100))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button {
                    modelManager.cancelDownload(model)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            } else {
                Button("下载") {
                    Task { await modelManager.download(model) }
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.ink)
                .controlSize(.small)
            }
        }
    }
}

private struct AddAIProfileSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var provider: AIProviderType = .custom
    @State private var name = ""
    @State private var baseURL = AIProviderType.custom.defaultBaseURL
    @State private var model = AIProviderType.custom.defaultModel
    @State private var apiKey = ""

    let onAdd: (_ name: String, _ provider: AIProviderType, _ baseURL: String, _ model: String, _ apiKey: String) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Picker("接口类型", selection: $provider) {
                    ForEach(AIProviderType.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .onChange(of: provider) { _, newProvider in
                    baseURL = newProvider.defaultBaseURL
                    model = newProvider.defaultModel
                }

                TextField("显示名称（如 DeepSeek / Kimi）", text: $name)
                if provider != .gemini {
                    TextField("Base URL", text: $baseURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }
                TextField("模型名称", text: $model)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("API Key", text: $apiKey)
            }
            .navigationTitle("添加 AI 接口")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        onAdd(name, provider, baseURL, model, apiKey)
                        dismiss()
                    }
                }
            }
        }
    }
}
