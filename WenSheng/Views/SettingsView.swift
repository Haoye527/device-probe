import SwiftUI
import SwiftData

struct SettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var modelManager: ModelDownloadManager
    @EnvironmentObject private var aiService: AIService
    @EnvironmentObject private var queueManager: TranscriptionQueueManager
    @Query private var recordings: [RecordingItem]

    @State private var apiKeyInput = ""
    @State private var showAPIKeyPlain = false
    @State private var testStatus = ""
    @State private var profileTestStatuses: [UUID: String] = [:]
    @State private var testingProfileIDs: Set<UUID> = []
    @State private var isBatchTesting = false
    @State private var cleanupStatus = ""
    @State private var showUndownloadedModels = false
    @State private var modelSearch = ""
    @State private var showAddProfileSheet = false
    @State private var qwenAPIKeyInput = ""
    @State private var showQwenAPIKeyPlain = false
    @State private var qwenTestStatus = ""
    @State private var showQwenConfig = false
    @FocusState private var focusedField: String?

    private var estimatedAudioMB: Double {
        recordings.reduce(0) { sum, item in
            guard let url = item.audioFileURL,
                  let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.doubleValue
            else { return sum }
            return sum + size / 1_000_000
        }
    }

    private var activeLanguagePacks: [OfflineModelID] {
        OfflineModelID.languagePacks.filter {
            modelManager.isDownloaded($0) || modelManager.downloadingProgress[$0] != nil
        }
    }

    private var undownloadedLanguagePacks: [OfflineModelID] {
        let base = OfflineModelID.languagePacks.filter {
            !modelManager.isDownloaded($0) && modelManager.downloadingProgress[$0] == nil
        }
        let query = modelSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return base }
        return base.filter { pack in
            pack.title.localizedCaseInsensitiveContains(query)
                || pack.languages.contains {
                    $0.name.localizedCaseInsensitiveContains(query)
                        || $0.code.localizedCaseInsensitiveContains(query)
                }
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                PrimaryTabHeader(title: "设置")

                Form {
                    storageSection
                    recognitionEngineSection
                    modelsSection
                    aiProfilesSection

                    // 底部留白，避免设置底部卡片与输入框被悬浮 TabBar / 后台转写条遮挡
                    Section {
                        Color.clear
                            .frame(height: queueManager.isBusy ? 148 : 96)
                            .listRowBackground(Color.clear)
                    }
                }
                .contentMargins(.top, 4, for: .scrollContent)
                .scrollDismissesKeyboard(.interactively)
            }
            .background(Color(.systemGroupedBackground))
            .toolbar(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") { focusedField = nil }
                }
            }
            .onAppear {
                if let active = aiService.selectedProfile {
                    apiKeyInput = aiService.apiKey(for: active.id)
                }
                qwenAPIKeyInput = QwenASREngine.readAPIKey()
                showQwenConfig = (queueManager.engineType == .qwenASRFlash || queueManager.engineType == .qwenASRFiletrans)
            }
            .onChange(of: queueManager.engineType) { _, newEngine in
                if newEngine == .qwenASRFlash || newEngine == .qwenASRFiletrans {
                    showQwenConfig = true
                }
            }
            .onChange(of: aiService.selectedProfileID) { _, newID in
                apiKeyInput = newID.map { aiService.apiKey(for: $0) } ?? ""
                testStatus = ""
            }
            .sheet(isPresented: $showAddProfileSheet) {
                AddAIProfileSheet { name, provider, baseURL, model, key in
                    let created = aiService.addProfile(
                        name: name,
                        provider: provider,
                        baseURL: baseURL,
                        model: model,
                        apiKey: key
                    )
                    apiKeyInput = aiService.apiKey(for: created.id)
                    testStatus = ""
                }
            }
        }
    }

    // MARK: - 存储管理

    private var storageSection: some View {
        Section("存储空间管理") {
            let modelMB = modelManager.totalModelSizeMB()
            let audioMB = estimatedAudioMB
            let total = max(modelMB + audioMB, 1)

            VStack(alignment: .leading, spacing: 8) {
                GeometryReader { geo in
                    HStack(spacing: 2) {
                        Rectangle()
                            .fill(.blue)
                            .frame(width: geo.size.width * (modelMB / total))
                        Rectangle()
                            .fill(.orange)
                            .frame(width: geo.size.width * (audioMB / total))
                    }
                    .clipShape(Capsule())
                }
                .frame(height: 10)

                HStack {
                    Label("离线模型 \(String(format: "%.1f", modelMB)) MB", systemImage: "circle.fill")
                        .foregroundStyle(.blue)
                    Spacer()
                    Label("原始音频 \(String(format: "%.1f", audioMB)) MB", systemImage: "circle.fill")
                        .foregroundStyle(.orange)
                }
                .font(.caption)
            }

            Button("一键清理已转写原音频（保留文字与标星）", role: .destructive) {
                cleanNonStarredAudio()
            }
            if !cleanupStatus.isEmpty {
                Text(cleanupStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - 识别引擎与中文精度

    private var recognitionEngineSection: some View {
        Section {
            Picker("转写引擎", selection: $queueManager.engineType) {
                ForEach(ASREngineType.allCases) { engine in
                    Text(engine.rawValue).tag(engine)
                }
            }

            if queueManager.engineType == .tinyASR {
                Toggle("高精度搜索（Beam = 8，提升中文准确率）", isOn: $queueManager.highAccuracyBeam)
            }

            DisclosureGroup("千问 ASR API 设置（DashScope 百炼）", isExpanded: $showQwenConfig) {
                HStack {
                    Text("区域预设")
                        .font(.subheadline)
                    Spacer()
                    Button("国内（北京）") {
                        queueManager.qwenBaseURL = "https://dashscope.aliyuncs.com/api/v1"
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    Button("国际（新加坡）") {
                        queueManager.qwenBaseURL = "https://dashscope-intl.aliyuncs.com/api/v1"
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                TextField("DashScope Base URL", text: $queueManager.qwenBaseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .focused($focusedField, equals: "qwenBaseURL")

                HStack(spacing: 8) {
                    Group {
                        if showQwenAPIKeyPlain {
                            TextField("DashScope API Key（自动保存）", text: $qwenAPIKeyInput)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        } else {
                            SecureField("DashScope API Key（自动保存）", text: $qwenAPIKeyInput)
                        }
                    }
                    .focused($focusedField, equals: "qwenAPIKey")
                    .onChange(of: qwenAPIKeyInput) { _, val in
                        QwenASREngine.saveAPIKey(val)
                    }

                    let hasQwenKey = !qwenAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    Text(hasQwenKey ? "已存" : "未填")
                        .font(.caption2)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background((hasQwenKey ? Color.green : Color.orange).opacity(0.15), in: Capsule())
                        .foregroundStyle(hasQwenKey ? Color.green : Color.orange)

                    Button {
                        showQwenAPIKeyPlain.toggle()
                    } label: {
                        Image(systemName: showQwenAPIKeyPlain ? "eye.slash" : "eye")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                }

                TextField("Flash 模型名", text: $queueManager.qwenFlashModel)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: "qwenFlashModel")

                TextField("Filetrans 模型名", text: $queueManager.qwenFiletransModel)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: "qwenFiletransModel")

                Toggle("开启 ITN（数字与标点规范化）", isOn: $queueManager.qwenEnableITN)
                Toggle("开启说话人分离（区分发言人，长音频适用）", isOn: $queueManager.qwenEnableDiarization)

                HStack {
                    Button("测试千问 ASR 连通性") {
                        QwenASREngine.saveAPIKey(qwenAPIKeyInput)
                        qwenTestStatus = "正在测试..."
                        let targetModel = queueManager.engineType == .qwenASRFiletrans
                            ? queueManager.qwenFiletransModel
                            : queueManager.qwenFlashModel
                        Task {
                            do {
                                try await QwenASREngine.shared.testConnectivity(
                                    baseURL: queueManager.qwenBaseURL,
                                    apiKey: qwenAPIKeyInput,
                                    model: targetModel
                                )
                                qwenTestStatus = "✅ 连接与鉴权正常"
                            } catch {
                                qwenTestStatus = "❌ \(error.localizedDescription)"
                            }
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()

                    if !qwenAPIKeyInput.isEmpty {
                        Button("清空 Key", role: .destructive) {
                            qwenAPIKeyInput = ""
                            QwenASREngine.saveAPIKey("")
                            qwenTestStatus = ""
                        }
                        .font(.caption)
                        .buttonStyle(.borderless)
                    }
                }

                if !qwenTestStatus.isEmpty {
                    Text(qwenTestStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Toggle("转写完成后自动 AI 同音纠错", isOn: $queueManager.autoAICorrect)
        } header: {
            Text("语音识别引擎与精度")
        } footer: {
            Text(engineFooterText)
        }
    }

    private var engineFooterText: String {
        switch queueManager.engineType {
        case .tinyASR:
            return "TinyASR 为开源 35MB 轻量端侧模型，纯本地离线；中文口语若偶发同音错字，可开启「自动 AI 同音纠错」或在详情页点「AI 同音纠错」。"
        case .appleSpeech:
            return "苹果系统引擎中文准确度与标点显著更高（支持端侧离线听写，若系统未缓存离线包将自动联网兜底）。"
        case .qwenASRFlash:
            return "千问 Flash（qwen-audio-3.1-asr-flash）：自动按 60 秒分片直接发送 WAV Base64 识别，无需配置 OSS，适合中短录音快速转写。"
        case .qwenASRFiletrans:
            return "千问长音频（qwen-audio-3.1-asr-flash-filetrans）：自动上传音频至百炼临时 OSS 并异步轮询，返回毫秒级精确句段时间戳，适合长时间会议与导入音频。"
        }
    }

    // MARK: - 模型管理（折叠未下载模型，支持搜索与按需下载）

    @ViewBuilder
    private var modelsSection: some View {
        Section("辅助模型") {
            Toggle("使用国内镜像加速下载 (hf-mirror)", isOn: $modelManager.useMirror)
            modelRow(.vad)
            modelRow(.lid)
        }

        Section("TinyASR 语言模型") {
            if activeLanguagePacks.isEmpty {
                Text("尚未下载任何语言模型，可在下方展开选择需要的语种下载。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(activeLanguagePacks) { model in
                    modelRow(model)
                }
            }

            let totalUndownloaded = OfflineModelID.languagePacks.count - activeLanguagePacks.count
            if totalUndownloaded > 0 {
                DisclosureGroup(
                    "未下载语言模型（\(totalUndownloaded) 个，点此展开按需下载）",
                    isExpanded: $showUndownloadedModels
                ) {
                    TextField("搜索语种（如 英语、日语、粤语）", text: $modelSearch)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: "modelSearch")

                    ForEach(undownloadedLanguagePacks) { model in
                        modelRow(model)
                    }
                }
            }

            if let lastError = modelManager.lastError {
                Text(lastError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    // MARK: - AI 接口管理（切换、新增、编辑、删除）

    @ViewBuilder
    private var aiProfilesSection: some View {
        Section {
            if !aiService.profiles.isEmpty {
                aiProfilesBatchTestRow
            }

            if aiService.profiles.isEmpty {
                Text("暂无 AI 接口配置，点击下方按钮添加。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(aiService.profiles) { profile in
                    aiProfileRow(profile)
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
            }
        } header: {
            Text("AI 分析接口（列表可逐个测试、切换与删除）")
        }

        if let active = aiService.selectedProfile {
            activeAIProfileSection(active)
        }
    }

    private var aiProfilesBatchTestRow: some View {
        HStack {
            Button {
                testAllProfiles()
            } label: {
                if isBatchTesting {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("正在逐个测试全部接口...")
                    }
                } else {
                    Label("逐个测试全部接口", systemImage: "bolt.horizontal.circle.fill")
                }
            }
            .disabled(isBatchTesting)

            Spacer()

            if let active = aiService.selectedProfile {
                Button("测当前") {
                    testSingleProfile(active)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(testingProfileIDs.contains(active.id))
            }
        }
    }

    private func aiProfileRow(_ profile: AIProfile) -> some View {
        let isSelected = profile.id == aiService.selectedProfile?.id
        let isTesting = testingProfileIDs.contains(profile.id)
        let rowStatus = profileTestStatuses[profile.id]
        let hasKey = !aiService.apiKey(for: profile.id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Button {
                    aiService.selectProfile(profile)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(profile.name)
                                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                    .foregroundStyle(.primary)
                                Text(hasKey ? "已存 Key" : "未填 Key")
                                    .font(.caption2)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background((hasKey ? Color.green : Color.orange).opacity(0.15), in: Capsule())
                                    .foregroundStyle(hasKey ? Color.green : Color.orange)
                            }
                            Text("\(profile.provider.rawValue) · \(profile.model)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if !isSelected && hasKey {
                    Button("设为默认") {
                        aiService.selectProfile(profile)
                    }
                    .font(.caption2.weight(.medium))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                Button {
                    testSingleProfile(profile)
                } label: {
                    if isTesting {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("测试")
                            .font(.caption.weight(.medium))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(isTesting)

                Button(role: .destructive) {
                    aiService.deleteProfile(profile)
                } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(4)
                }
                .buttonStyle(.borderless)
            }

            if let rowStatus, !rowStatus.isEmpty {
                Text(rowStatus)
                    .font(.caption2)
                    .foregroundStyle(rowStatus.hasPrefix("✅") ? Color.green : Color.red)
                    .padding(.leading, 28)
            }
        }
    }

    private func activeAIProfileSection(_ active: AIProfile) -> some View {
        Section("当前接口参数（\(active.name)）") {
            TextField("接口名称", text: profileBinding(\.name, for: active))
                .focused($focusedField, equals: "profileName")

            if active.provider != .gemini {
                TextField("Base URL", text: profileBinding(\.baseURL, for: active))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .focused($focusedField, equals: "baseURL")
            }

            TextField("模型名称", text: profileBinding(\.model, for: active))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focusedField, equals: "modelName")

            HStack {
                Group {
                    if showAPIKeyPlain {
                        TextField("输入 API Key", text: $apiKeyInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else {
                        SecureField("输入 API Key（自动保存）", text: $apiKeyInput)
                    }
                }
                .focused($focusedField, equals: "apiKey")
                .onChange(of: apiKeyInput) { _, val in
                    aiService.setAPIKey(val, for: active.id)
                }

                Button {
                    showAPIKeyPlain.toggle()
                } label: {
                    Image(systemName: showAPIKeyPlain ? "eye.slash" : "eye")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
            }

            HStack {
                Button("测试接口连通性") {
                    aiService.setAPIKey(apiKeyInput, for: active.id)
                    testStatus = "正在测试..."
                    Task {
                        do {
                            try await aiService.testProfile(active)
                            testStatus = "✅ 连接成功"
                            profileTestStatuses[active.id] = "✅ 连接成功"
                        } catch {
                            testStatus = "❌ \(error.localizedDescription)"
                            profileTestStatuses[active.id] = "❌ \(error.localizedDescription)"
                        }
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()
                if !apiKeyInput.isEmpty {
                    Button("清空 Key", role: .destructive) {
                        apiKeyInput = ""
                        aiService.setAPIKey("", for: active.id)
                        profileTestStatuses.removeValue(forKey: active.id)
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                }
            }

            if !testStatus.isEmpty {
                Text(testStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func testSingleProfile(_ profile: AIProfile) {
        if profile.id == aiService.selectedProfile?.id {
            aiService.setAPIKey(apiKeyInput, for: profile.id)
        }
        testingProfileIDs.insert(profile.id)
        profileTestStatuses[profile.id] = "⏳ 正在测试..."
        Task {
            do {
                try await aiService.testProfile(profile)
                if !aiService.hasAPIKeyForSelectedProfile, profile.id != aiService.selectedProfile?.id {
                    aiService.selectProfile(profile)
                    profileTestStatuses[profile.id] = "✅ 连接成功（当前默认未填 Key，已自动设为默认）"
                    testStatus = "✅ 连接成功"
                } else {
                    profileTestStatuses[profile.id] = "✅ 连接成功"
                    if profile.id == aiService.selectedProfile?.id {
                        testStatus = "✅ 连接成功"
                    }
                }
            } catch {
                let msg = "❌ \(error.localizedDescription)"
                profileTestStatuses[profile.id] = msg
                if profile.id == aiService.selectedProfile?.id {
                    testStatus = msg
                }
            }
            testingProfileIDs.remove(profile.id)
        }
    }

    private func testAllProfiles() {
        if let active = aiService.selectedProfile {
            aiService.setAPIKey(apiKeyInput, for: active.id)
        }
        let targets = aiService.profiles
        guard !targets.isEmpty else { return }
        isBatchTesting = true
        Task {
            for profile in targets {
                testingProfileIDs.insert(profile.id)
                profileTestStatuses[profile.id] = "⏳ 正在测试..."
                do {
                    try await aiService.testProfile(profile)
                    profileTestStatuses[profile.id] = "✅ 连接成功"
                } catch {
                    profileTestStatuses[profile.id] = "❌ \(error.localizedDescription)"
                }
                testingProfileIDs.remove(profile.id)
            }
            isBatchTesting = false
        }
    }

    private func profileBinding(_ keyPath: WritableKeyPath<AIProfile, String>, for profile: AIProfile) -> Binding<String> {
        Binding(
            get: {
                aiService.profiles.first(where: { $0.id == profile.id })?[keyPath: keyPath] ?? profile[keyPath: keyPath]
            },
            set: { newValue in
                guard var current = aiService.profiles.first(where: { $0.id == profile.id }) else { return }
                current[keyPath: keyPath] = newValue
                aiService.updateProfile(current)
            }
        )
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
                    .foregroundStyle(.green)
                Button(role: .destructive) {
                    modelManager.delete(model)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.bordered)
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
                .controlSize(.small)
            }
        }
    }

    private func cleanNonStarredAudio() {
        var cleanedCount = 0
        var freedBytes: Double = 0
        for item in recordings where !item.isStarred && !item.isAudioCleaned && !item.segments.isEmpty {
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

                TextField("显示名称（如 DeepSeek / Kimi / 公司接口）", text: $name)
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
