import SwiftUI

/// 左侧覆盖式抽屉主页：不右推主页面（零裁切），展示用户占位区、录制统计热力图以及「导入音频 / 最近删除」快捷入口。
struct SideDrawerView: View {
    let activeRecordings: [RecordingItem]
    let deletedCount: Int
    let onClose: () -> Void
    let onImportAudio: () -> Void
    let onOpenTrash: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // 顶部用户区占位（无广告/升级条，极简克制）
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(AppTheme.ink.opacity(0.08))
                        .frame(width: 44, height: 44)
                    Image(systemName: "person.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("闻声用户")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text("本地离线语音记忆库")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(Color.secondary.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭侧边栏")
            }
            .padding(.top, 8)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    // 搬入抽屉的录制统计（年/月/天切换、总条数、总时长、转写耗时）
                    RecordingStatsCard(recordings: activeRecordings)

                    // 常用功能分组
                    VStack(spacing: 0) {
                        Button {
                            onClose()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                onImportAudio()
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "square.and.arrow.down")
                                    .font(.body)
                                    .foregroundStyle(AppTheme.accent)
                                    .frame(width: 24)
                                Text("导入音频")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 13)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Divider()
                            .padding(.leading, 50)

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
                    }
                    .background(AppTheme.cardSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(AppTheme.borderSubtle, lineWidth: 0.8)
                    )
                }
                .padding(.bottom, 24)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(AppTheme.pageBackground.ignoresSafeArea())
    }
}
