# 闻声 (WenSheng) — iOS 17+ 离线语音记录与 AI 分析 App

基于 **SwiftUI + SwiftData + TinyASR (Rust C-API) + BYOK AI** 构建的苹果原生风格录音与个人记忆库应用。

## 核心特性
- **iPhone 后台录音 & 多渠道导入**：支持 `AVAudioEngine` 息屏持续录制、来电自动暂停恢复、录音中「标记重点」，以及从文件/语音备忘录导入 `.m4a`/`.mp3`/`.wav` 并自动转为 16kHz Mono PCM。
- **TinyASR 端侧离线识别**：通过 GitHub Actions 编译 `libtinyasr.a` 静态库集成；支持中英文、Silero-VAD、TinyLID 模型按需下载，不占 IPA 体积。
- **v2.0 体验优化全落地**：
  1. 拇指区悬浮胶囊开录 + 录音重点打点
  2. VAD 声波缩略轴（含黄点标记）+ 逐字稿轻编辑与一键重生成摘要
  3. 非阻塞底部迷你转写条 + 缺失语种模型就地引导下载
  4. 多模板 AI 摘要独立切换（会议纪要 / 访谈整理 / 待办清单）+ 洞察范围筛选与快捷提问芯片
  5. 原生 SwipeActions / ContextMenu + 分段彩色存储条与一键清理原音频
- **全接口 BYOK AI 分析**：内置 **OpenAI**、**Google Gemini 原生接口**、**第三方 OpenAI 兼容接口**（DeepSeek / 通义 / Kimi / Ollama 等），API Key 安全存于 iOS Keychain。

## 如何使用 GitHub Actions 自动编译 Unsigned IPA
1. 在 GitHub 新建一个仓库（公开或私有均可）。
2. 将本压缩包解压后的所有文件（包含 `.github/` 目录）推送到仓库的 `main` 分支：
   ```bash
   git init
   git add .
   git commit -m "Initial commit: WenSheng iOS v1.0"
   git branch -M main
   git remote add origin https://github.com/<你的用户名>/<仓库名>.git
   git push -u origin main
   ```
3. 打开 GitHub 仓库的 **Actions** 页面，点击 **Build Unsigned IPA** 工作流，等待约 5–10 分钟编译完成。
4. 在 Workflow Run 底部的 **Artifacts** 中下载 `WenSheng-unsigned-ipa`，解压即可获得 `WenSheng-unsigned.ipa`，使用 AltStore / SideStore / TrollStore / 巨魔或自签工具安装到 iPhone（需 iOS 17.0+）。
