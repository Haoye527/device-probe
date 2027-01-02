import SwiftUI
import UIKit

enum AppColorSchemeMode: String, CaseIterable, Identifiable {
    case system = "跟随系统"
    case light = "浅色"
    case dark = "深色"

    var id: String { rawValue }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    static func from(_ raw: String) -> AppColorSchemeMode {
        AppColorSchemeMode(rawValue: raw) ?? .system
    }
}

/// 闻声统一三色极简设计系统（中性黑白灰基底 + 3 个核心语义色，完整适配深色/浅色高对比度）：
/// 1. `ink`（墨黑 / 深色模式纯白）：选中态、主按钮、重点徽标与高对比标题
/// 2. `accent`（理性蓝，深色模式自动提亮）：播放进度、跳转链接、AI 结构标识与热力图阶梯
/// 3. `danger`（录制红，深色模式自动提亮）：开始录音、录制状态与危险/失败提示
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

    static let accent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.28, green: 0.57, blue: 1.00, alpha: 1.0)
            : UIColor(red: 0.15, green: 0.42, blue: 0.90, alpha: 1.0)
    })

    static let danger = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 1.00, green: 0.37, blue: 0.38, alpha: 1.0)
            : UIColor(red: 0.86, green: 0.22, blue: 0.24, alpha: 1.0)
    })

    static let cardSurface = Color(.secondarySystemGroupedBackground)
    static let pageBackground = Color(.systemGroupedBackground)
    static let borderSubtle = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.14)
            : UIColor(white: 0.0, alpha: 0.08)
    })

    static func heatColor(level: Int) -> Color {
        switch level {
        case 1: return accent.opacity(0.24)
        case 2: return accent.opacity(0.46)
        case 3: return accent.opacity(0.72)
        case 4: return accent
        default: return Color.secondary.opacity(0.16)
        }
    }
}
