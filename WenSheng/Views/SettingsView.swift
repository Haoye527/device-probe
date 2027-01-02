import SwiftUI
import SwiftData
import UniformTypeIdentifiers

// MARK: - 二级子页：语音转文字（引擎配置 + 转写耗时统计）

struct VoiceToTextSettingsView: View {
    let recordings: [RecordingItem]
    @EnvironmentObject private var queueManager: TranscriptionQueueManager
    @State private var qwenEndpointCount = 0

    private var timedItems: [RecordingItem] {
        recordings
            .filter { $0.transcriptionDurationSeconds > 0 }
            .sorted { $0.createdAt > $1.createdAt }
    }

    var body: some View {
        Form {
            Section("转写引擎") {
                Picker("默认转写引擎", selection: $queueManager.engineType) {
                    ForEach(ASREngineType.allCases) { engine in
                        Text(engine.rawValue).tag(engine)
                    }
                }

                if queueManager.engineType == .qwenASR {
                    NavigationLink(destination: QwenASRSettingsView(onCredentialsChanged: {
                        refreshQwenCount()
                    })) {
                        HStack {
                            Text("千问 API 与高并发池")
                            Spacer()
                            Text(qwenEndpointCount > 0 ? "已配 \(qwenEndpointCount) 节点" : "未填 Key")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(qwenEndpointCount > 0 ? AppTheme.accent : AppTheme.danger)
                        }
                    }
                    Toggle("极速切片并发（≤20 分钟秒出稿）", isOn: $queueManager.qwenFastConcurrentMode)
                    if queueManager.qwenFastConcurrentMode {
                        Toggle("超长录音（>20 分钟）自动改用 Filetrans", isOn: $queueManager.qwenLongAudioAutoFiletrans)
                    }
                } else if queueManager.engineType == .tinyASR {
                    Toggle("高精度搜索（Beam = 8）", isOn: $queueManager.highAccuracyBeam)
                }

                Toggle("转写后自动 AI 纠错", isOn: $queueManager.autoAICorrect)
            }

            Section("转写耗时统计") {
                if timedItems.isEmpty {
                    Text("暂无转写耗时记录，完成语音转写后会在此累计耗时与倍速。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    let audioSum = timedItems.reduce(0.0) { $0 + $1.duration }
                    let costSum = timedItems.reduce(0.0) { $0 + $1.transcriptionDurationSeconds }
                    let speed = costSum > 0.1 ? audioSum / costSum : 0

                    HStack(spacing: 8) {
                        Image(systemName: "bolt.horizontal.circle.fill")
                            .font(.body)
                            .foregroundStyle(AppTheme.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("转写耗时：\(timedItems.count) 条共耗时 \(formatTime(costSum))")
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                            Text("累计处理音频 \(formatTime(audioSum))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if speed >= 1 {
                            Text(String(format: "%.1fx 倍速", speed))
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(AppTheme.accent.opacity(0.12), in: Capsule())
                                .foregroundStyle(AppTheme.accent)
                        }
                    }

                    ForEach(timedItems.prefix(12)) { item in
                        let itemSpeed = item.transcriptionDurationSeconds > 0.1
                            ? item.duration / item.transcriptionDurationSeconds
                            : 0
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .font(.subheadline)
                                    .lineLimit(1)
                                Text("\(item.transcriptionEngineName.isEmpty ? "语音引擎" : item.transcriptionEngineName) · 音频 \(formatTime(item.duration))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(formatTime(item.transcriptionDurationSeconds))
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                if itemSpeed >= 1 {
                                    Text(String(format: "%.1fx", itemSpeed))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(AppTheme.accent)
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("语音转文字")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            refreshQwenCount()
        }
    }

    private func refreshQwenCount() {
        let creds = (try? QwenASREngine.resolvedCredentials(
            primaryBaseURL: queueManager.qwenBaseURL,
            primaryAPIKey: QwenASREngine.readAPIKey()
        )) ?? []
        qwenEndpointCount = creds.count
    }
}

// MARK: - 二级子页：每日自动备份（文件 / iCloud 云盘）

struct BackupSettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var backupService: BackupService

    @State private var showFolderPicker = false
    @State private var folderError: String?
    @State private var manualReportText = ""

    var body: some View {
        Form {
            Section {
                Toggle("每天自动增量备份", isOn: $backupService.autoDailyBackupEnabled)

                Picker("备份内容", selection: $backupService.contentMode) {
                    ForEach(BackupContentMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
            } header: {
                Text("自动备份策略")
            } footer: {
                Text("开启后，每天打开 App 或新增转写完成时，仅增量写入当天新增或有更新的内容，不重复占用空间。")
            }

            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("当前目标位置")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(backupService.destinationDisplayName)
                        .font(.subheadline.weight(.medium))
                }

                Button {
                    showFolderPicker = true
                } label: {
                    Label("选择「iCloud 云盘」或「文件」文件夹", systemImage: "icloud.and.arrow.up")
                        .foregroundStyle(AppTheme.accent)
                }

                if backupService.hasCustomFolder {
                    Button("恢复默认本地目录（我的 iPhone / 闻声）") {
                        backupService.clearCustomFolder()
                    }
                    .foregroundStyle(.secondary)
                }
            } header: {
                Text("备份目录")
            } footer: {
                Text("提示：通过系统「文件」选择器授权 iCloud 云盘文件夹后，无需开发者付费证书即可把每日文字/录音自动同步到 iCloud；未选外部目录时默认存于「文件 App -> 我的 iPhone -> 闻声 -> WenShengBackups」。")
            }

            Section("手动执行与状态") {
                Button {
                    Task {
                        let report = await backupService.performBackup(modelContext: modelContext, isAutomatic: false)
                        manualReportText = report.summaryText
                    }
                } label: {
                    HStack {
                        Text("立即增量备份")
                        Spacer()
                        if backupService.isBackingUp {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .foregroundStyle(AppTheme.accent)
                .disabled(backupService.isBackingUp)

                if !manualReportText.isEmpty {
                    Text(manualReportText)
                        .font(.caption)
                        .foregroundStyle(AppTheme.accent)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("最近一次结果")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(backupService.lastBackupStatus)
                        .font(.caption)
                        .foregroundStyle(.primary)
                }
            }
        }
        .navigationTitle("自动备份")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(
            isPresented: $showFolderPicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                do {
                    try backupService.setCustomFolder(url: url)
                    manualReportText = "已绑定目录：\(backupService.destinationDisplayName)"
                } catch {
                    folderError = "无法访问该目录：\(error.localizedDescription)"
                }
            case .failure(let error):
                folderError = error.localizedDescription
            }
        }
        .alert("目录授权失败", isPresented: Binding(
            get: { folderError != nil },
            set: { if !$0 { folderError = nil } }
        )) {
            Button("确定", role: .cancel) { folderError = nil }
        } message: {
            Text(folderError ?? "")
        }
    }
}

// MARK: - 二级子页：千问 API 与高并发多节点池配置

struct QwenASRSettingsView: View {
    @EnvironmentObject private var queueManager: TranscriptionQueueManager
    var onCredentialsChanged: () -> Void

    @State private var apiKey = QwenASREngine.readAPIKey()
    @State private var showPlain = false
    @State private var extraEndpoints: [QwenAPIEndpoint] = QwenASREngine.loadExtraEndpoints()
    @State private var testStatus = ""
    @State private var isTestingPool = false
    @State private var showBatchImport = false
    @State private var batchKeysText = ""
    @State private var batchRegionURL = QwenASREngine.defaultBaseURL
    @State private var showAdvanced = false

    var body: some View {
        Form {
            Section("主节点凭证") {
                HStack {
                    Text("区域预设")
                    Spacer()
                    Button("北京") {
                        queueManager.qwenBaseURL = "https://dashscope.aliyuncs.com/api/v1"
                        onCredentialsChanged()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    Button("新加坡") {
                        queueManager.qwenBaseURL = "https://dashscope-intl.aliyuncs.com/api/v1"
                        onCredentialsChanged()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                TextField("Base URL", text: $queueManager.qwenBaseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .onChange(of: queueManager.qwenBaseURL) { _, _ in
                        onCredentialsChanged()
                    }

                VStack(alignment: .leading, spacing: 6) {
                    let hasPrimaryKey = !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    HStack {
                        Text("主节点 Key（可留空）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(hasPrimaryKey ? "已填" : "未填 · 使用下方节点池")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(hasPrimaryKey ? AppTheme.accent : Color.secondary)
                    }
                    HStack {
                        Group {
                            if showPlain {
                                TextField("输入主节点 DashScope API Key（可选）", text: $apiKey)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                            } else {
                                SecureField("输入主节点 DashScope API Key（可选）", text: $apiKey)
                            }
                        }
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onChange(of: apiKey) { _, val in
                            QwenASREngine.saveAPIKey(val)
                            onCredentialsChanged()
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
            }

            Section {
                if extraEndpoints.isEmpty {
                    Text("添加多个 DashScope Key 或跨地域节点，高并发切片会自动均衡分发并遇限流秒切换。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach($extraEndpoints) { $ep in
                        NavigationLink(destination: ExtraQwenEndpointDetailView(endpoint: $ep, onSaved: {
                            QwenASREngine.saveExtraEndpoints(extraEndpoints)
                            onCredentialsChanged()
                        })) {
                            let hasKey = !QwenASREngine.readExtraAPIKey(for: ep.id)
                                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(ep.name)
                                        .font(.subheadline.weight(.medium))
                                    Text(ep.baseURL.contains("intl") ? "新加坡节点" : "国内/自定义节点")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(ep.isEnabled ? (hasKey ? "已启用" : "未填 Key") : "已停用")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(ep.isEnabled && hasKey ? AppTheme.accent : Color.secondary)
                            }
                        }
                    }
                    .onDelete { indexSet in
                        for idx in indexSet {
                            QwenASREngine.saveExtraAPIKey("", for: extraEndpoints[idx].id)
                        }
                        extraEndpoints.remove(atOffsets: indexSet)
                        QwenASREngine.saveExtraEndpoints(extraEndpoints)
                        onCredentialsChanged()
                    }
                }

                Button {
                    let item = QwenAPIEndpoint(
                        name: "备用节点 \(extraEndpoints.count + 1)",
                        baseURL: queueManager.qwenBaseURL
                    )
                    extraEndpoints.append(item)
                    QwenASREngine.saveExtraEndpoints(extraEndpoints)
                    onCredentialsChanged()
                } label: {
                    Label("新增单个节点", systemImage: "plus.circle")
                        .foregroundStyle(AppTheme.accent)
                }

                Button {
                    batchKeysText = ""
                    batchRegionURL = queueManager.qwenBaseURL
                    showBatchImport = true
                } label: {
                    Label("批量导入多个 Key（每行一个）", systemImage: "square.stack.3d.up")
                        .foregroundStyle(AppTheme.accent)
                }

                Button {
                    testPoolConnectivity()
                } label: {
                    HStack {
                        Text("测试全部千问节点连通性")
                        Spacer()
                        if isTestingPool { ProgressView().controlSize(.small) }
                    }
                }
                .foregroundStyle(AppTheme.accent)
                .disabled(isTestingPool)

                if !testStatus.isEmpty {
                    Text(testStatus)
                        .font(.caption)
                        .foregroundStyle(testStatus.contains("失败") ? AppTheme.danger : AppTheme.accent)
                }
            } header: {
                Text("多 API 并发池（提速与防 429 限流）")
            }

            Section {
                Toggle("极速切片并发（30-45s 静音边界切分）", isOn: $queueManager.qwenFastConcurrentMode)

                if queueManager.qwenFastConcurrentMode {
                    Toggle("超长录音（>20 分钟）自动改用 Filetrans", isOn: $queueManager.qwenLongAudioAutoFiletrans)
                }

                Picker("单 Key 并发路数", selection: $queueManager.qwenConcurrencyPerKey) {
                    Text("6 路（稳健）").tag(6)
                    Text("10 路（推荐 · ~1分钟）").tag(10)
                    Text("14 路（高速）").tag(14)
                    Text("18 路（极限）").tag(18)
                }

                Toggle("遇 429 限流自动逐级兜底", isOn: $queueManager.qwen429AutoFallback)

                Toggle("开启 ITN（数字与标点规范化）", isOn: $queueManager.qwenEnableITN)

                if !queueManager.qwenFastConcurrentMode {
                    Toggle("开启说话人分离（仅长音频 Filetrans）", isOn: $queueManager.qwenEnableDiarization)
                }

                DisclosureGroup("模型名称高级设置", isExpanded: $showAdvanced) {
                    TextField("Flash 并发切片模型", text: $queueManager.qwenFlashModel)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Filetrans 长音频模型", text: $queueManager.qwenFiletransModel)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            } header: {
                Text("并发与切片策略")
            } footer: {
                if queueManager.qwen429AutoFallback {
                    Text("429 兜底顺序：池内降速并秒切其余 Key → 自动转千问 Filetrans 异步通道 → 端侧苹果/TinyASR 离线兜底。")
                }
            }
        }
        .navigationTitle("千问 API 与高并发")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            apiKey = QwenASREngine.readAPIKey()
        }
        .sheet(isPresented: $showBatchImport) {
            NavigationStack {
                Form {
                    Picker("所属区域", selection: $batchRegionURL) {
                        Text("北京（国内）").tag("https://dashscope.aliyuncs.com/api/v1")
                        Text("新加坡（国际）").tag("https://dashscope-intl.aliyuncs.com/api/v1")
                    }
                    Section("粘贴多个 DashScope API Key（每行一个）") {
                        TextEditor(text: $batchKeysText)
                            .font(.system(.caption, design: .monospaced))
                            .frame(minHeight: 160)
                    }
                }
                .navigationTitle("批量导入 Key")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("取消") { showBatchImport = false }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("导入") {
                            importBatchKeys()
                            showBatchImport = false
                        }
                        .fontWeight(.semibold)
                    }
                }
            }
        }
    }

    private func importBatchKeys() {
        let lines = batchKeysText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return }

        var existingKeys = Set(extraEndpoints.map { QwenASREngine.readExtraAPIKey(for: $0.id) })
        existingKeys.insert(apiKey.trimmingCharacters(in: .whitespacesAndNewlines))

        for key in lines {
            if apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                apiKey = key
                QwenASREngine.saveAPIKey(key)
                existingKeys.insert(key)
                continue
            }
            guard !existingKeys.contains(key) else { continue }
            existingKeys.insert(key)
            let ep = QwenAPIEndpoint(
                name: "节点 \(extraEndpoints.count + 2)",
                baseURL: batchRegionURL,
                isEnabled: true
            )
            extraEndpoints.append(ep)
            QwenASREngine.saveExtraAPIKey(key, for: ep.id)
        }
        QwenASREngine.saveExtraEndpoints(extraEndpoints)
        onCredentialsChanged()
    }

    private func testPoolConnectivity() {
        QwenASREngine.saveAPIKey(apiKey)
        QwenASREngine.saveExtraEndpoints(extraEndpoints)
        isTestingPool = true
        testStatus = "正在并发校验所有启用节点..."
        let targetModel = queueManager.qwenFlashModel
        let primaryBase = queueManager.qwenBaseURL
        let primaryKey = apiKey

        Task {
            do {
                let creds = try QwenASREngine.resolvedCredentials(primaryBaseURL: primaryBase, primaryAPIKey: primaryKey)
                var okCount = 0
                var failMsgs: [String] = []
                for cred in creds {
                    do {
                        try await QwenASREngine.shared.testConnectivity(
                            baseURL: cred.apiBase.absoluteString,
                            apiKey: cred.apiKey,
                            model: targetModel
                        )
                        okCount += 1
                    } catch {
                        failMsgs.append("\(cred.label): \(error.localizedDescription)")
                    }
                }
                if failMsgs.isEmpty {
                    testStatus = "全部 \(okCount) 个节点连通正常（最大并发 \(min(okCount * queueManager.qwenConcurrencyPerKey, 32)) 路）"
                } else {
                    testStatus = "成功 \(okCount) 个，失败：\(failMsgs.joined(separator: "；"))"
                }
            } catch {
                testStatus = "失败：\(error.localizedDescription)"
            }
            isTestingPool = false
        }
    }
}

private struct ExtraQwenEndpointDetailView: View {
    @Binding var endpoint: QwenAPIEndpoint
    let onSaved: () -> Void
    @State private var keyInput = ""
    @State private var showPlain = false

    var body: some View {
        Form {
            Toggle("启用该节点", isOn: $endpoint.isEnabled)
                .onChange(of: endpoint.isEnabled) { _, _ in onSaved() }

            TextField("节点名称", text: $endpoint.name)
                .onChange(of: endpoint.name) { _, _ in onSaved() }

            HStack {
                Text("区域")
                Spacer()
                Button("北京") {
                    endpoint.baseURL = "https://dashscope.aliyuncs.com/api/v1"
                    onSaved()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                Button("新加坡") {
                    endpoint.baseURL = "https://dashscope-intl.aliyuncs.com/api/v1"
                    onSaved()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            TextField("Base URL", text: $endpoint.baseURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .onChange(of: endpoint.baseURL) { _, _ in onSaved() }

            HStack {
                Group {
                    if showPlain {
                        TextField("DashScope API Key", text: $keyInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else {
                        SecureField("DashScope API Key", text: $keyInput)
                    }
                }
                .onChange(of: keyInput) { _, val in
                    QwenASREngine.saveExtraAPIKey(val, for: endpoint.id)
                    onSaved()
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
        .navigationTitle(endpoint.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            keyInput = QwenASREngine.readExtraAPIKey(for: endpoint.id)
        }
    }
}

// MARK: - 二级子页：AI 接口编辑与测试

struct AIProfileDetailView: View {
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

struct OfflineModelsDetailView: View {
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
                Button {
                    Task { await modelManager.download(model) }
                } label: {
                    Text("下载")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppTheme.inkForeground)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(AppTheme.ink, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

struct AddAIProfileSheet: View {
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
