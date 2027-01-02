import SwiftUI
import UIKit

/// 闻声统一三色极简设计系统（中性黑白灰基底 + 3 个核心语义色）：
/// 1. `ink`（墨黑 / 深色模式纯白）：选中态、主按钮、重点徽标与高对比标题
/// 2. `accent`（理性蓝）：播放进度、跳转链接、AI 结构标识与热力图阶梯
/// 3. `danger`（录制红）：开始录音、录制状态与危险/失败提示
enum AppTheme {
    static let ink = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.96, green: 0.96, blue: 0.97, alpha: 1.0)
            : UIColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 1.0)
    })

    static let inkForeground = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 1.0)
            : UIColor.white
    })

    static let accent = Color(red: 0.15, green: 0.42, blue: 0.90)
    static let danger = Color(red: 0.86, green: 0.22, blue: 0.24)

    static let cardSurface = Color(.secondarySystemGroupedBackground)
    static let pageBackground = Color(.systemGroupedBackground)
    static let borderSubtle = Color.primary.opacity(0.08)

    static func heatColor(level: Int) -> Color {
        switch level {
        case 1: return accent.opacity(0.22)
        case 2: return accent.opacity(0.45)
        case 3: return accent.opacity(0.72)
        case 4: return accent
        default: return Color.secondary.opacity(0.14)
        }
    }
}
