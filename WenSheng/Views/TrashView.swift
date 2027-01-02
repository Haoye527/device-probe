import SwiftUI
import SwiftData

/// 「最近删除」视图：展示软删除的录音记录，支持恢复到时间线或彻底清除音频与数据。
struct TrashView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \RecordingItem.deletedAt, order: .reverse) private var allRecordings: [RecordingItem]
    @State private var showEmptyConfirm = false

    private var deletedItems: [RecordingItem] {
        allRecordings.filter { $0.isDeleted }
    }

    var body: some View {
        NavigationStack {
            Group {
                if deletedItems.isEmpty {
                    ContentUnavailableView(
                        "最近删除为空",
                        systemImage: "trash",
                        description: Text("在时间线左滑删除的录音会暂存在这里，支持随时恢复")
                    )
                } else {
                    List {
                        Section {
                            ForEach(deletedItems) { item in
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(item.title)
                                            .font(.subheadline.weight(.semibold))
                                            .lineLimit(1)
                                        HStack(spacing: 6) {
                                            Text(formatTime(item.duration))
                                                .monospacedDigit()
                                            if let deletedAt = item.deletedAt {
                                                Text("· 删除于")
                                                Text(deletedAt, style: .date)
                                            }
                                        }
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    }

                                    Spacer()

                                    Button("恢复") {
                                        restore(item)
                                    }
                                    .font(.caption.weight(.semibold))
                                    .buttonStyle(.bordered)
                                    .tint(AppTheme.accent)
                                    .controlSize(.small)
                                }
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        permanentlyDelete(item)
                                    } label: {
                                        Label("彻底删除", systemImage: "trash.slash")
                                    }
                                }
                                .swipeActions(edge: .leading) {
                                    Button {
                                        restore(item)
                                    } label: {
                                        Label("恢复", systemImage: "arrow.uturn.backward")
                                    }
                                    .tint(AppTheme.accent)
                                }
                            }
                        } footer: {
                            Text("左滑可彻底删除并释放原音频空间，右滑可快速恢复到时间线。")
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .background(AppTheme.pageBackground)
            .navigationTitle("最近删除")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                if !deletedItems.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("清空", role: .destructive) {
                            showEmptyConfirm = true
                        }
                        .foregroundStyle(AppTheme.danger)
                    }
                }
            }
            .confirmationDialog("彻底清空最近删除？", isPresented: $showEmptyConfirm, titleVisibility: .visible) {
                Button("全部彻底删除", role: .destructive) {
                    for item in deletedItems {
                        permanentlyDelete(item)
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将永久删除 \(deletedItems.count) 条记录及其原音频文件，无法恢复。")
            }
        }
    }

    private func restore(_ item: RecordingItem) {
        item.isDeleted = false
        item.deletedAt = nil
        try? modelContext.save()
    }

    private func permanentlyDelete(_ item: RecordingItem) {
        if let url = item.audioFileURL {
            try? FileManager.default.removeItem(at: url)
        }
        modelContext.delete(item)
        try? modelContext.save()
    }
}
