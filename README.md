# 信息自测（DeviceProbe）

一个单文件 SwiftUI App，用来亲眼看看：一个普通 iOS App 在你的 iPhone 上到底能获取到什么信息。
中文界面，iOS 16 及以上，Bundle ID 为 `com.haoye.deviceprobe`。

## 界面分区

- **设备**：型号标识（如 `iPhone15,4`）和对应机型、系统版本、屏幕尺寸/分辨率/刷新率/亮度、是否录屏投屏、IDFV、IDFA 与跟踪授权（ATT）状态。
- **系统环境**：首选语言、区域、时区、App Store 地区、深色模式、字体档位、无障碍开关（旁白、减弱动态效果等）、低电量模式、发热状态。
- **硬件状态**：电池电量与状态、存储总容量与剩余空间、物理内存、CPU 核心数、开机时长与推算开机时间。
- **网络（重点）**：
  - `NWPathMonitor` 的网络路径状态、当前使用的接口类型（Wi-Fi / 蜂窝 / other，VPN 隧道通常算 other）、可用接口、是否计费网络、是否低数据模式；
  - `getifaddrs` 列出的全部网卡及 IPv4/IPv6 地址和掩码；
  - **utun 隧道判定结论**：如果有带 IPv4 地址的 `utun` 接口，极可能开着 VPN / 代理隧道（`198.18.x.x` 是代理软件常用的假 IP 网段，特征更明显）。别的 App 就是这样认出你开了 VPN 的；
  - 系统代理设置（`CFNetworkCopySystemProxySettings`）；
  - 尝试读取 `/etc/resolv.conf` 看 DNS 配置（沙盒可能不让读，读不到会如实显示）。
- **公网出口（唯一联网动作）**：见下。
- **授权区**：按钮逐项请求——位置、相册数量、通讯录数量、日历、提醒事项、今日运动步数、蓝牙周边设备扫描、相机/麦克风授权状态、Face ID / Touch ID 类型、剪贴板是否有内容（只显示有无，不读内容）、跟踪授权与 IDFA。计数类只数数量，不读内容。
- **App 探测（50 个，紧跟分析）**：在 `Info.plist` 的 `LSApplicationQueriesSchemes` 里预先声明了 50 个 scheme（iOS 上限），覆盖代理/VPN（Shadowrocket、Quantumult X、Clash）、境外社交（Telegram、YouTube、X、Instagram、WhatsApp、Facebook、Messenger、TikTok）、加密货币（Bybit、欧易 OKX、币安）、AI（ChatGPT、Claude）、国内常用（微信、QQ、支付宝、淘宝、抖音、快手、小红书、微博、哔哩哔哩、Soul、探探、国家反诈中心等）及电商/生活/地图/音乐/银行等。探测区紧跟「分析」之后，分析里有按敏感类别的总结。未在白名单声明的 scheme，`canOpenURL` 一律返回 false，用 `UIApplication.shared.canOpenURL` 逐个显示「检测到 / 未检测到」。只能知道装没装，读不到对方 App 的任何内容；未检测到也可能是对方改了 scheme，不等于一定没装。iOS 限制每个 App 最多声明 50 个 scheme。
- **拿不到的**：手机号、IMEI、序列号、真实 MAC 地址、UDID、Apple ID、其他 App 的数据、短信/通话/聊天记录、电池健康度、Face ID 人脸数据等——无公开接口，静态说明。

右上角有「刷新」和「复制全部」按钮。复制结果里可能包含你的位置、出口 IP 等信息，粘贴给别人前先想清楚。

## 唯一联网动作

App **默认不联网**。唯一的联网动作是你在「公网出口」一节手动点按「查询公网出口 IP」按钮：
那时会向 `https://ipwho.is/` 发一次请求，显示服务器看到的你的出口 IP、IP 类型、国家、地区、城市、ASN、运营商/组织和出口时区。
不点这个按钮，App 不会发出任何网络请求。注意：点按后 ipwho.is 就能看到你的出口 IP（任何你访问的服务器本来就能看到）。

## 设计约束

- 不使用需要特殊 entitlement 的功能（没有 HealthKit、WiFi SSID、Sign in with Apple、iCloud），保证免费签名侧载也能装。
- 全部权限用途说明都在 `Info.plist` 里，中文。
- SwiftUI 生命周期，启动屏用 `UILaunchScreen` 空 dict，不引用任何 storyboard。

## 如何用 GitHub Actions 编译

仓库里带了 `.github/workflows/build.yml`，不需要 XcodeGen / CocoaPods：

1. 把本目录推到一个 GitHub 仓库（公开仓库的 macOS runner 编译不限分钟数；私有仓库会消耗 Actions 额度）。
2. 推送后会自动触发 `Build unsigned IPA` 工作流，也可以在仓库的 Actions 页手动点 `Run workflow`。
3. 工作流在 macOS runner 上用 `xcrun swiftc` 直接编译 arm64 / iOS 16.0 目标，手工组装 `Payload/DeviceProbe.app`，打成未签名 `DeviceProbe-unsigned.ipa`。
4. 编译完成后，在该次运行页面底部的 Artifacts 里下载 `DeviceProbe-unsigned`。

## 安装说明（重要）

产物是**未签名 IPA**，不能直接装到 iPhone 上。需要用你自己的 Apple ID 签名后安装，常用办法：

- **AltStore / SideStore**：在电脑或手机上用你的 Apple ID 给 IPA 签名安装。免费 Apple ID 签的 App 有效期 7 天，到期需要续签；同时最多装 3 个自签 App。
- 其他支持自签的侧载工具同理。

签名工具可能会改 Bundle ID，这是正常现象，不影响自测功能。

## 文件清单

- `DeviceProbe.swift`：全部源码，单文件。
- `Info.plist`：Bundle 信息、权限用途说明、50 个 URL Scheme 白名单。
- `Assets.xcassets`：App 图标（1024），编译时用 actool 打进 App。
- `.github/workflows/build.yml`：GitHub Actions 编译脚本。
- `README.md`：本文件。


## v1.3 五菜单
底部 TabView：总览 / 设备 / 网络 / 探测（50 App 按类分组）/ 权限。每页复制本页，右上角复制全部。
