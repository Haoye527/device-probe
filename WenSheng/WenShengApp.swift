import SwiftUI
import SwiftData

@main
struct WenShengApp: App {
    @StateObject private var recorder = AudioRecorderService()
    @StateObject private var modelManager = ModelDownloadManager()
    @StateObject private var queueManager = TranscriptionQueueManager()
    @StateObject private var aiService = AIService()
    @StateObject private var backupService = BackupService()

    private let sharedModelContainer: ModelContainer
    private let containerErrorMessage: String?
    @AppStorage("app_color_scheme") private var colorSchemeRaw = AppColorSchemeMode.system.rawValue
    @State private var showContainerWarning = false

    init() {
        let schema = Schema([
            RecordingItem.self,
            TranscriptSegment.self,
            ActionItem.self,
            AIAnalysisRecord.self,
            BookmarkMarker.self,
            DailyJournalNote.self,
            DailyReviewRecord.self
        ])
        let persistentConfig = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
        do {
            self.sharedModelContainer = try ModelContainer(for: schema, configurations: [persistentConfig])
            self.containerErrorMessage = nil
        } catch {
            // 数据库异常或结构迁移失败时降级到内存库保证应用可打开，避免启动闪退循环
            let fallbackConfig = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
            if let memoryContainer = try? ModelContainer(for: schema, configurations: [fallbackConfig]) {
                self.sharedModelContainer = memoryContainer
                self.containerErrorMessage = "本地数据库加载失败，已临时切换为内存模式（本次会话记录不会持久保存）：\(error.localizedDescription)"
            } else {
                fatalError("Could not create ModelContainer: \(error)")
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            MainTabView()
                .environmentObject(recorder)
                .environmentObject(modelManager)
                .environmentObject(queueManager)
                .environmentObject(aiService)
                .environmentObject(backupService)
                .preferredColorScheme(AppColorSchemeMode.from(colorSchemeRaw).colorScheme)
                .onAppear {
                    if containerErrorMessage != nil {
                        showContainerWarning = true
                    }
                }
                .alert("数据库提示", isPresented: $showContainerWarning) {
                    Button("知道了", role: .cancel) {}
                } message: {
                    Text(containerErrorMessage ?? "")
                }
        }
        .modelContainer(sharedModelContainer)
    }
}
