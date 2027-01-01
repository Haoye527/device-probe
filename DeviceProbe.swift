// DeviceProbe.swift
// 信息自测 App：列出一个普通 iOS App 在本机能获取到什么信息。
// 默认不联网。唯一联网动作是用户手动点按「查询公网出口」按钮，
// 那时会向 https://ipwho.is/ 发一次请求，显示出口 IP 等信息。
// 不使用 HealthKit / WiFi SSID / Sign in with Apple / iCloud 等需要特殊 entitlement 的功能，
// 保证免费签名侧载也能安装。

import SwiftUI
import UIKit
import Foundation
import Darwin
import CFNetwork
import Network
import CoreLocation
import Photos
import Contacts
import EventKit
import CoreMotion
import CoreBluetooth
import AVFoundation
import LocalAuthentication
import AppTrackingTransparency
import AdSupport
import StoreKit

// MARK: - 小工具

struct Row: Identifiable {
    let id: String
    let name: String
    let value: String
}

func makeRows(_ pairs: [(String, String)]) -> [Row] {
    return pairs.enumerated().map { index, pair in
        Row(id: "\(index)-\(pair.0)", name: pair.0, value: pair.1)
    }
}

func yesNo(_ flag: Bool) -> String {
    return flag ? "是" : "否"
}

func byteText(_ bytes: Int64) -> String {
    return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

func dateText(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "zh_CN")
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return formatter.string(from: date)
}

func durationText(_ seconds: TimeInterval) -> String {
    let total = Int(seconds)
    let days = total / 86400
    let hours = (total % 86400) / 3600
    let minutes = (total % 3600) / 60
    if days > 0 {
        return "\(days) 天 \(hours) 小时 \(minutes) 分钟"
    }
    return "\(hours) 小时 \(minutes) 分钟"
}

// MARK: - 数据模型（网络路径监听、授权请求、公网出口查询）

final class ProbeModel: NSObject, ObservableObject, CLLocationManagerDelegate, CBCentralManagerDelegate {

    // NWPathMonitor 结果
    @Published var pathStatus: String = "等待中…"
    @Published var pathInterfaces: String = "等待中…"
    @Published var pathKinds: String = "等待中…"
    @Published var pathExpensive: String = "等待中…"
    @Published var pathConstrained: String = "等待中…"

    // 授权区每一项的结果，key 是项目 id
    @Published var permissionResults: [String: String] = [:]

    // 公网出口查询结果（手动点按才有）
    @Published var publicIPText: String = "尚未查询（App 默认不联网）"
    @Published var publicIPLoading: Bool = false

    @Published var copiedHint: Bool = false

    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "deviceprobe.pathmonitor")

    private let locationManager = CLLocationManager()
    private let eventStore = EKEventStore()
    private let pedometer = CMPedometer()
    private var bluetoothManager: CBCentralManager?
    private var discoveredPeripherals: Set<UUID> = []

    override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBest

        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            let statusText: String
            switch path.status {
            case .satisfied:
                statusText = "satisfied（有可用网络路径）"
            case .unsatisfied:
                statusText = "unsatisfied（无可用网络路径）"
            case .requiresConnection:
                statusText = "requiresConnection（需要建立连接）"
            @unknown default:
                statusText = "未知状态"
            }
            var kinds: [String] = []
            if path.usesInterfaceType(.wifi) { kinds.append("wifi") }
            if path.usesInterfaceType(.cellular) { kinds.append("cellular") }
            if path.usesInterfaceType(.wiredEthernet) { kinds.append("wiredEthernet") }
            if path.usesInterfaceType(.loopback) { kinds.append("loopback") }
            if path.usesInterfaceType(.other) { kinds.append("other（VPN 隧道通常算这一类）") }
            let interfacesText = path.availableInterfaces
                .map { "\($0.name)（\(interfaceTypeText($0.type))）" }
                .joined(separator: "\n")
            DispatchQueue.main.async {
                self.pathStatus = statusText
                self.pathKinds = kinds.isEmpty ? "无" : kinds.joined(separator: "、")
                self.pathInterfaces = interfacesText.isEmpty ? "无" : interfacesText
                self.pathExpensive = yesNo(path.isExpensive)
                self.pathConstrained = yesNo(path.isConstrained)
            }
        }
        pathMonitor.start(queue: pathQueue)
    }

    func setResult(_ key: String, _ text: String) {
        DispatchQueue.main.async {
            self.permissionResults[key] = text
        }
    }

    // MARK: 授权请求

    func requestLocation() {
        let status = locationManager.authorizationStatus
        switch status {
        case .notDetermined:
            setResult("location", "正在请求授权…")
            locationManager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            setResult("location", "已授权，正在定位…")
            locationManager.requestLocation()
        case .denied, .restricted:
            setResult("location", "已被拒绝/受限，系统不会再弹框，需去设置里改")
        @unknown default:
            setResult("location", "未知授权状态")
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        if status == .authorizedWhenInUse || status == .authorizedAlways {
            setResult("location", "已授权，正在定位…")
            manager.requestLocation()
        } else if status == .denied || status == .restricted {
            setResult("location", "授权被拒绝")
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        let text = "纬度 \(loc.coordinate.latitude)\n经度 \(loc.coordinate.longitude)\n水平精度 ±\(Int(loc.horizontalAccuracy)) 米\n海拔 \(Int(loc.altitude)) 米\n速度 \(loc.speed < 0 ? "未知" : "\(loc.speed) 米/秒")\n定位时间 \(dateText(loc.timestamp))"
        setResult("location", text)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        setResult("location", "定位失败：\(error.localizedDescription)")
    }

    func requestPhotos() {
        setResult("photos", "正在请求授权…")
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { [weak self] status in
            guard let self = self else { return }
            switch status {
            case .authorized:
                let count = PHAsset.fetchAssets(with: nil).count
                self.setResult("photos", "已授权（全部照片），相册里共有 \(count) 项（只数数量，没读内容）")
            case .limited:
                let count = PHAsset.fetchAssets(with: nil).count
                self.setResult("photos", "已授权（仅选中的照片），能看到 \(count) 项")
            case .denied, .restricted:
                self.setResult("photos", "授权被拒绝/受限")
            case .notDetermined:
                self.setResult("photos", "尚未决定")
            @unknown default:
                self.setResult("photos", "未知授权状态")
            }
        }
    }

    func requestContacts() {
        setResult("contacts", "正在请求授权…")
        let store = CNContactStore()
        store.requestAccess(for: .contacts) { [weak self] granted, error in
            guard let self = self else { return }
            if let error = error {
                self.setResult("contacts", "请求出错：\(error.localizedDescription)")
                return
            }
            if !granted {
                self.setResult("contacts", "授权被拒绝")
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                var count = 0
                let request = CNContactFetchRequest(keysToFetch: [CNContactGivenNameKey as CNKeyDescriptor])
                do {
                    try store.enumerateContacts(with: request) { _, _ in
                        count += 1
                    }
                    self.setResult("contacts", "已授权，通讯录里共有 \(count) 位联系人（只数数量，没读内容）")
                } catch {
                    self.setResult("contacts", "已授权，但读取失败：\(error.localizedDescription)")
                }
            }
        }
    }

    func requestCalendar() {
        setResult("calendar", "正在请求授权…")
        let finish: (Bool, Error?) -> Void = { [weak self] granted, error in
            guard let self = self else { return }
            if let error = error {
                self.setResult("calendar", "请求出错：\(error.localizedDescription)")
                return
            }
            if !granted {
                self.setResult("calendar", "授权被拒绝")
                return
            }
            let calendarCount = self.eventStore.calendars(for: .event).count
            let now = Date()
            let later = now.addingTimeInterval(30 * 24 * 3600)
            let predicate = self.eventStore.predicateForEvents(withStart: now, end: later, calendars: nil)
            let eventCount = self.eventStore.events(matching: predicate).count
            self.setResult("calendar", "已授权，共有 \(calendarCount) 个日历，未来 30 天有 \(eventCount) 个日程（只数数量）")
        }
        if #available(iOS 17.0, *) {
            eventStore.requestFullAccessToEvents(completion: finish)
        } else {
            eventStore.requestAccess(to: .event, completion: finish)
        }
    }

    func requestReminders() {
        setResult("reminders", "正在请求授权…")
        let finish: (Bool, Error?) -> Void = { [weak self] granted, error in
            guard let self = self else { return }
            if let error = error {
                self.setResult("reminders", "请求出错：\(error.localizedDescription)")
                return
            }
            if !granted {
                self.setResult("reminders", "授权被拒绝")
                return
            }
            let listCount = self.eventStore.calendars(for: .reminder).count
            let predicate = self.eventStore.predicateForReminders(in: nil)
            self.eventStore.fetchReminders(matching: predicate) { reminders in
                let count = reminders?.count ?? 0
                self.setResult("reminders", "已授权，共有 \(listCount) 个提醒事项列表、\(count) 条提醒（只数数量）")
            }
        }
        if #available(iOS 17.0, *) {
            eventStore.requestFullAccessToReminders(completion: finish)
        } else {
            eventStore.requestAccess(to: .reminder, completion: finish)
        }
    }

    func requestMotion() {
        if !CMPedometer.isStepCountingAvailable() {
            setResult("motion", "这台设备不支持计步")
            return
        }
        setResult("motion", "正在请求授权并读取今日步数…")
        let start = Calendar.current.startOfDay(for: Date())
        pedometer.queryPedometerData(from: start, to: Date()) { [weak self] data, error in
            guard let self = self else { return }
            if let error = error {
                self.setResult("motion", "读取失败（可能未授权）：\(error.localizedDescription)")
                return
            }
            if let data = data {
                let distance = data.distance?.intValue ?? 0
                self.setResult("motion", "已授权，今天走了 \(data.numberOfSteps.intValue) 步，约 \(distance) 米")
            } else {
                self.setResult("motion", "已授权，但没有数据")
            }
        }
    }

    func requestBluetooth() {
        setResult("bluetooth", "正在请求授权…")
        discoveredPeripherals.removeAll()
        if bluetoothManager == nil {
            bluetoothManager = CBCentralManager(
                delegate: self,
                queue: nil,
                options: [CBCentralManagerOptionShowPowerAlertKey: false]
            )
        } else if let manager = bluetoothManager {
            centralManagerDidUpdateState(manager)
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            setResult("bluetooth", "蓝牙已开启，正在扫描周边设备 5 秒…")
            discoveredPeripherals.removeAll()
            central.scanForPeripherals(withServices: nil, options: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self = self else { return }
                central.stopScan()
                self.setResult("bluetooth", "蓝牙已开启，5 秒内扫到 \(self.discoveredPeripherals.count) 个周边蓝牙设备（只数数量）")
            }
        case .poweredOff:
            setResult("bluetooth", "蓝牙已关闭")
        case .unauthorized:
            setResult("bluetooth", "蓝牙授权被拒绝")
        case .unsupported:
            setResult("bluetooth", "这台设备不支持蓝牙 LE")
        case .resetting:
            setResult("bluetooth", "蓝牙正在重置")
        case .unknown:
            setResult("bluetooth", "蓝牙状态未知")
        @unknown default:
            setResult("bluetooth", "蓝牙状态未知")
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        discoveredPeripherals.insert(peripheral.identifier)
    }

    func requestCameraAndMicrophone() {
        setResult("cameraMic", "正在请求授权…")
        AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                guard let self = self else { return }
                let camera = avStatusText(AVCaptureDevice.authorizationStatus(for: .video))
                let mic = avStatusText(AVCaptureDevice.authorizationStatus(for: .audio))
                self.setResult("cameraMic", "相机：\(camera)\n麦克风：\(mic)\n（只看授权状态，没有打开相机/麦克风）")
            }
        }
    }

    func checkBiometry() {
        let context = LAContext()
        var error: NSError?
        let canUse = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        let typeText: String
        switch context.biometryType {
        case .faceID:
            typeText = "Face ID（面容）"
        case .touchID:
            typeText = "Touch ID（指纹）"
        case .none:
            typeText = "无生物识别"
        @unknown default:
            typeText = "未知类型"
        }
        var text = "生物识别类型：\(typeText)\n当前可用：\(yesNo(canUse))"
        if let error = error {
            text += "\n不可用原因：\(error.localizedDescription)"
        }
        text += "\n（App 只能让系统验证是不是本人，拿不到人脸/指纹数据）"
        setResult("biometry", text)
    }

    func checkClipboard() {
        let board = UIPasteboard.general
        let text = "剪贴板里有文字：\(yesNo(board.hasStrings))\n有链接：\(yesNo(board.hasURLs))\n有图片：\(yesNo(board.hasImages))\n有颜色：\(yesNo(board.hasColors))\n（只看有没有，没读内容；真要粘贴内容系统会弹提示）"
        setResult("clipboard", text)
    }

    func requestTracking() {
        setResult("tracking", "正在请求授权…")
        ATTrackingManager.requestTrackingAuthorization { [weak self] status in
            guard let self = self else { return }
            let idfa = ASIdentifierManager.shared().advertisingIdentifier.uuidString
            self.setResult("tracking", "跟踪授权状态：\(attStatusText(status))\nIDFA：\(idfa)")
        }
    }

    // MARK: 公网出口查询（唯一联网动作，手动触发）

    func queryPublicIP() {
        if publicIPLoading { return }
        publicIPLoading = true
        publicIPText = "正在请求 ipwho.is …"
        guard let url = URL(string: "https://ipwho.is/") else {
            publicIPLoading = false
            publicIPText = "URL 无效"
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        URLSession.shared.dataTask(with: request) { [weak self] data, _, error in
            guard let self = self else { return }
            DispatchQueue.main.async {
                self.publicIPLoading = false
                if let error = error {
                    self.publicIPText = "查询失败：\(error.localizedDescription)"
                    return
                }
                guard let data = data,
                      let object = try? JSONSerialization.jsonObject(with: data),
                      let dict = object as? [String: Any] else {
                    self.publicIPText = "查询失败：返回内容无法解析"
                    return
                }
                if let success = dict["success"] as? Bool, success == false {
                    let message = dict["message"] as? String ?? "未知错误"
                    self.publicIPText = "查询失败：\(message)"
                    return
                }
                let connection = dict["connection"] as? [String: Any] ?? [:]
                let timezone = dict["timezone"] as? [String: Any] ?? [:]
                let lines: [(String, String)] = [
                    ("出口 IP", stringValue(dict["ip"])),
                    ("IP 类型", stringValue(dict["type"])),
                    ("国家", stringValue(dict["country"])),
                    ("地区", stringValue(dict["region"])),
                    ("城市", stringValue(dict["city"])),
                    ("ASN", stringValue(connection["asn"])),
                    ("运营商/组织", stringValue(connection["isp"]) + " / " + stringValue(connection["org"])),
                    ("出口时区", stringValue(timezone["id"]))
                ]
                self.publicIPText = lines.map { "\($0.0)：\($0.1)" }.joined(separator: "\n")
            }
        }.resume()
    }
}

func stringValue(_ value: Any?) -> String {
    if let text = value as? String, !text.isEmpty {
        return text
    }
    if let number = value as? NSNumber {
        return number.stringValue
    }
    return "未知"
}

func interfaceTypeText(_ type: NWInterface.InterfaceType) -> String {
    switch type {
    case .wifi:
        return "wifi"
    case .cellular:
        return "cellular"
    case .wiredEthernet:
        return "wiredEthernet"
    case .loopback:
        return "loopback"
    case .other:
        return "other"
    @unknown default:
        return "未知"
    }
}

func avStatusText(_ status: AVAuthorizationStatus) -> String {
    switch status {
    case .authorized:
        return "已授权"
    case .denied:
        return "已拒绝"
    case .restricted:
        return "受限"
    case .notDetermined:
        return "尚未请求"
    @unknown default:
        return "未知"
    }
}

func attStatusText(_ status: ATTrackingManager.AuthorizationStatus) -> String {
    switch status {
    case .authorized:
        return "已授权（允许跟踪）"
    case .denied:
        return "已拒绝（IDFA 为全零）"
    case .restricted:
        return "受限"
    case .notDetermined:
        return "尚未请求"
    @unknown default:
        return "未知"
    }
}

// MARK: - 无需授权就能读到的信息

func machineIdentifier() -> String {
    var sysinfo = utsname()
    uname(&sysinfo)
    let mirror = Mirror(reflecting: sysinfo.machine)
    var identifier = ""
    for child in mirror.children {
        if let value = child.value as? Int8, value != 0 {
            identifier += String(UnicodeScalar(UInt8(value)))
        }
    }
    return identifier.isEmpty ? "未知" : identifier
}

func friendlyModelName(_ identifier: String) -> String {
    let table: [String: String] = [
        "iPhone14,2": "iPhone 13 Pro",
        "iPhone14,3": "iPhone 13 Pro Max",
        "iPhone14,4": "iPhone 13 mini",
        "iPhone14,5": "iPhone 13",
        "iPhone14,6": "iPhone SE（第 3 代）",
        "iPhone14,7": "iPhone 14",
        "iPhone14,8": "iPhone 14 Plus",
        "iPhone15,2": "iPhone 14 Pro",
        "iPhone15,3": "iPhone 14 Pro Max",
        "iPhone15,4": "iPhone 15",
        "iPhone15,5": "iPhone 15 Plus",
        "iPhone16,1": "iPhone 15 Pro",
        "iPhone16,2": "iPhone 15 Pro Max",
        "iPhone17,1": "iPhone 16 Pro",
        "iPhone17,2": "iPhone 16 Pro Max",
        "iPhone17,3": "iPhone 16",
        "iPhone17,4": "iPhone 16 Plus",
        "iPhone17,5": "iPhone 16e"
    ]
    return table[identifier] ?? "（对照表里没有这个标识）"
}

func deviceRows() -> [(String, String)] {
    let device = UIDevice.current
    let screen = UIScreen.main
    let identifier = machineIdentifier()
    let idfv = device.identifierForVendor?.uuidString ?? "拿不到"
    let idfa = ASIdentifierManager.shared().advertisingIdentifier.uuidString
    let att = attStatusText(ATTrackingManager.trackingAuthorizationStatus)
    let idiom: String
    switch device.userInterfaceIdiom {
    case .phone:
        idiom = "iPhone"
    case .pad:
        idiom = "iPad"
    case .mac:
        idiom = "Mac"
    case .tv:
        idiom = "Apple TV"
    case .carPlay:
        idiom = "CarPlay"
    case .unspecified:
        idiom = "未指定"
    @unknown default:
        idiom = "未知"
    }
    let orientation: String
    switch device.orientation {
    case .portrait:
        orientation = "竖屏"
    case .portraitUpsideDown:
        orientation = "竖屏（倒置）"
    case .landscapeLeft:
        orientation = "横屏（左）"
    case .landscapeRight:
        orientation = "横屏（右）"
    case .faceUp:
        orientation = "平放（屏幕朝上）"
    case .faceDown:
        orientation = "平放（屏幕朝下）"
    case .unknown:
        orientation = "未知"
    @unknown default:
        orientation = "未知"
    }
    return [
        ("型号标识", "\(identifier)（\(friendlyModelName(identifier))）"),
        ("设备类型", "\(device.model) / \(device.localizedModel) / \(idiom)"),
        ("设备名称", "\(device.name)（iOS 16+ 默认只给通用名，拿不到你起的名字）"),
        ("系统版本", "\(device.systemName) \(device.systemVersion)"),
        ("系统版本串", ProcessInfo.processInfo.operatingSystemVersionString),
        ("屏幕逻辑尺寸", "\(Int(screen.bounds.width)) × \(Int(screen.bounds.height)) pt"),
        ("屏幕物理像素", "\(Int(screen.nativeBounds.width)) × \(Int(screen.nativeBounds.height)) px"),
        ("屏幕缩放倍数", "\(screen.scale)（原生 \(screen.nativeScale)）"),
        ("屏幕最高刷新率", "\(screen.maximumFramesPerSecond) Hz"),
        ("屏幕亮度", "\(Int(screen.brightness * 100))%"),
        ("当前方向", orientation),
        ("正在录屏", yesNo(screen.isCaptured)),
        ("正在投屏/镜像", yesNo(screen.mirrored != nil)),
        ("支持多任务分屏", yesNo(device.isMultitaskingSupported)),
        ("IDFV（同开发者 App 共用）", idfv),
        ("IDFA（广告标识）", idfa),
        ("跟踪授权状态（ATT）", att)
    ]
}

func environmentRows(colorScheme: ColorScheme) -> [(String, String)] {
    let locale = Locale.current
    let timeZone = TimeZone.current
    let storefront = SKPaymentQueue.default().storefront?.countryCode ?? "拿不到"
    let offsetHours = Double(timeZone.secondsFromGMT()) / 3600.0
    return [
        ("首选语言", Locale.preferredLanguages.joined(separator: "、")),
        ("区域设置", locale.identifier),
        ("地区", locale.region?.identifier ?? "未知"),
        ("货币", locale.currency?.identifier ?? "未知"),
        ("日历系统", "\(Calendar.current.identifier)"),
        ("时区", "\(timeZone.identifier)（UTC\(offsetHours >= 0 ? "+" : "")\(offsetHours)）"),
        ("App Store 地区", storefront),
        ("深色模式", colorScheme == .dark ? "开" : "关"),
        ("字体大小档位", UIApplication.shared.preferredContentSizeCategory.rawValue),
        ("旁白 VoiceOver", yesNo(UIAccessibility.isVoiceOverRunning)),
        ("减弱动态效果", yesNo(UIAccessibility.isReduceMotionEnabled)),
        ("降低透明度", yesNo(UIAccessibility.isReduceTransparencyEnabled)),
        ("粗体文字", yesNo(UIAccessibility.isBoldTextEnabled)),
        ("增强对比度", yesNo(UIAccessibility.isDarkerSystemColorsEnabled)),
        ("单声道音频", yesNo(UIAccessibility.isMonoAudioEnabled)),
        ("低电量模式", yesNo(ProcessInfo.processInfo.isLowPowerModeEnabled)),
        ("发热状态", thermalText(ProcessInfo.processInfo.thermalState))
    ]
}

func thermalText(_ state: ProcessInfo.ThermalState) -> String {
    switch state {
    case .nominal:
        return "正常（nominal）"
    case .fair:
        return "轻微发热（fair）"
    case .serious:
        return "明显发热（serious）"
    case .critical:
        return "严重发热（critical）"
    @unknown default:
        return "未知"
    }
}

func hardwareRows() -> [(String, String)] {
    let device = UIDevice.current
    let info = ProcessInfo.processInfo
    let batteryLevel = device.batteryLevel < 0 ? "拿不到" : "\(Int(device.batteryLevel * 100))%"
    let batteryState: String
    switch device.batteryState {
    case .charging:
        batteryState = "充电中"
    case .full:
        batteryState = "已充满"
    case .unplugged:
        batteryState = "未插电"
    case .unknown:
        batteryState = "未知"
    @unknown default:
        batteryState = "未知"
    }
    var storageTotal = "拿不到"
    var storageFree = "拿不到"
    var storageImportant = "拿不到"
    if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory()) {
        if let total = attrs[.systemSize] as? NSNumber {
            storageTotal = byteText(total.int64Value)
        }
        if let free = attrs[.systemFreeSize] as? NSNumber {
            storageFree = byteText(free.int64Value)
        }
    }
    let homeURL = URL(fileURLWithPath: NSHomeDirectory())
    if let values = try? homeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
       let capacity = values.volumeAvailableCapacityForImportantUsage {
        storageImportant = byteText(capacity)
    }
    let bootDate = Date().addingTimeInterval(-info.systemUptime)
    return [
        ("电池电量", batteryLevel),
        ("电池状态", batteryState),
        ("存储总容量", storageTotal),
        ("存储剩余空间", storageFree),
        ("重要用途可用空间", storageImportant),
        ("物理内存", byteText(Int64(info.physicalMemory))),
        ("CPU 核心数", "\(info.processorCount)（当前可用 \(info.activeProcessorCount)）"),
        ("开机时长", durationText(info.systemUptime)),
        ("推算开机时间", dateText(bootDate)),
        ("主机名", info.hostName)
    ]
}

// MARK: - 网络（重点区）

struct InterfaceInfo {
    let name: String
    let family: String
    let address: String
    let netmask: String
    let isUp: Bool
}

func numericAddress(_ sockaddrPointer: UnsafeMutablePointer<sockaddr>?) -> String {
    guard let pointer = sockaddrPointer else { return "" }
    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
    let result = getnameinfo(
        pointer,
        socklen_t(pointer.pointee.sa_len),
        &host,
        socklen_t(host.count),
        nil,
        0,
        NI_NUMERICHOST
    )
    if result != 0 {
        return ""
    }
    return String(cString: host)
}

func allInterfaces() -> [InterfaceInfo] {
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else {
        return []
    }
    defer { freeifaddrs(ifaddr) }
    var result: [InterfaceInfo] = []
    var cursor: UnsafeMutablePointer<ifaddrs>? = first
    while let current = cursor {
        let entry = current.pointee
        let name = String(cString: entry.ifa_name)
        if let addr = entry.ifa_addr {
            let family = addr.pointee.sa_family
            if family == UInt8(AF_INET) || family == UInt8(AF_INET6) {
                let address = numericAddress(addr)
                let netmask = numericAddress(entry.ifa_netmask)
                // IFF_UP 的值是 0x1
                let isUp = (entry.ifa_flags & 0x1) != 0
                result.append(InterfaceInfo(
                    name: name,
                    family: family == UInt8(AF_INET) ? "IPv4" : "IPv6",
                    address: address,
                    netmask: netmask,
                    isUp: isUp
                ))
            }
        }
        cursor = entry.ifa_next
    }
    return result.sorted { a, b in
        if a.name != b.name { return a.name < b.name }
        return a.family < b.family
    }
}

func utunVerdict(_ interfaces: [InterfaceInfo]) -> String {
    let utunIPv4 = interfaces.filter { $0.name.hasPrefix("utun") && $0.family == "IPv4" && !$0.address.isEmpty }
    let utunAll = interfaces.filter { $0.name.hasPrefix("utun") }
    if !utunIPv4.isEmpty {
        var text = "检测到带 IPv4 地址的 utun 接口（"
        text += utunIPv4.map { "\($0.name)=\($0.address)" }.joined(separator: "、")
        text += "），极可能开着 VPN / 代理隧道。别的 App 就是这样认出来的。"
        if utunIPv4.contains(where: { $0.address.hasPrefix("198.18.") }) {
            text += " 其中 198.18.x.x 是代理软件常用的假 IP 网段，特征更明显。"
        }
        return text
    }
    if !utunAll.isEmpty {
        return "有 utun 接口但没有 IPv4 地址，可能是 iOS 系统自带的，未见明显 VPN 隧道。"
    }
    return "没有检测到 utun 接口，未见 VPN 隧道。"
}

func systemProxyText() -> String {
    guard let unmanaged = CFNetworkCopySystemProxySettings() else {
        return "拿不到系统代理设置"
    }
    let dict = unmanaged.takeRetainedValue() as NSDictionary
    if dict.count == 0 {
        return "系统代理设置为空"
    }
    let keys = dict.allKeys.compactMap { $0 as? String }.sorted()
    var lines: [String] = []
    for key in keys {
        let value = dict[key]
        lines.append("\(key) = \(String(describing: value ?? "nil"))")
    }
    return lines.joined(separator: "\n")
}

func resolvConfText() -> String {
    do {
        let content = try String(contentsOfFile: "/etc/resolv.conf", encoding: .utf8)
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "文件为空" : trimmed
    } catch {
        return "读不到（沙盒可能不让读）：\(error.localizedDescription)"
    }
}

func networkRows(model: ProbeModel) -> [(String, String)] {
    let interfaces = allInterfaces()
    let interfaceLines = interfaces.map { info -> String in
        var line = "\(info.name) [\(info.family)] \(info.address)"
        if !info.netmask.isEmpty {
            line += " 掩码 \(info.netmask)"
        }
        line += info.isUp ? "（up）" : "（down）"
        return line
    }
    return [
        ("网络路径状态", model.pathStatus),
        ("当前使用的接口类型", model.pathKinds),
        ("可用接口（NWPath）", model.pathInterfaces),
        ("计费网络（蜂窝/热点）", model.pathExpensive),
        ("低数据模式", model.pathConstrained),
        ("utun 隧道判定", utunVerdict(interfaces)),
        ("全部网卡地址（getifaddrs）", interfaceLines.isEmpty ? "无" : interfaceLines.joined(separator: "\n")),
        ("系统代理设置", systemProxyText()),
        ("DNS 配置 /etc/resolv.conf", resolvConfText())
    ]
}

// MARK: - URL Scheme 试探已安装 App（演示区）
// 原理：App 在 Info.plist 的 LSApplicationQueriesSchemes 里预先声明一组 scheme，
// 再用 canOpenURL 逐个问系统「这个 scheme 有没有 App 能打开」。
// 只能知道装没装，读不到对方 App 的任何内容；
// 未检测到也可能是对方改了 scheme，不等于一定没装。
// iOS 限制每个 App 最多声明 50 个 scheme。

func schemeProbeRows() -> [(String, String)] {
    let schemes: [(String, String)] = [
        ("微信", "weixin"),
        ("QQ", "mqq"),
        ("支付宝", "alipays"),
        ("淘宝", "taobao"),
        ("哔哩哔哩", "bilibili"),
        ("知乎", "zhihu"),
        ("微博", "sinaweibo"),
        ("小红书", "xhsdiscover"),
        ("抖音", "snssdk1128"),
        ("美团", "imeituan"),
        ("高德地图", "amapuri"),
        ("百度地图", "baidumap")
    ]
    return schemes.map { pair in
        let name = pair.0
        let scheme = pair.1
        var detected = false
        if let url = URL(string: "\(scheme)://") {
            detected = UIApplication.shared.canOpenURL(url)
        }
        return ("\(name)（\(scheme)://）", detected ? "检测到（大概率已安装）" : "未检测到")
    }
}

func unreachableRows() -> [(String, String)] {
    return [
        ("手机号", "无公开接口，拿不到（只能你自己填）"),
        ("IMEI", "无公开接口，拿不到"),
        ("序列号", "无公开接口，拿不到"),
        ("真实 MAC 地址", "拿不到，系统只给假的 02:00:00:00:00:00"),
        ("UDID", "无公开接口，拿不到"),
        ("Apple ID 邮箱/密码", "拿不到"),
        ("其他 App 的数据", "沙盒隔离，拿不到"),
        ("装了哪些 App", "拿不到完整列表；只能像演示区那样逐个试探预先声明的 URL Scheme（最多 50 个）"),
        ("短信/通话记录/聊天记录", "拿不到"),
        ("电池健康度/循环次数", "无公开接口，拿不到"),
        ("Face ID 人脸数据", "拿不到，只能让系统验证是不是本人")
    ]
}

// MARK: - 界面

@main
struct DeviceProbeApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

struct ContentView: View {
    @StateObject private var model = ProbeModel()
    @Environment(\.colorScheme) private var colorScheme
    @State private var refreshCount = 0

    var body: some View {
        NavigationView {
            List {
                Section(header: Text("说明"),
                        footer: Text("本 App 默认不联网。下面这些都是普通 App 不用授权、或经你授权后能读到的信息。唯一联网动作在「公网出口」一节，必须你手动点按才会请求。")) {
                    Text("已刷新 \(refreshCount) 次。点右上角「刷新」重新读取，点「复制」把全部结果复制到剪贴板。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    if model.copiedHint {
                        Text("已复制全部结果到剪贴板。注意：里面包含你的位置、出口 IP 等信息，粘贴给别人前先想清楚。")
                            .font(.footnote)
                            .foregroundColor(.orange)
                    }
                }

                infoSection(title: "设备", rows: deviceRows())
                infoSection(title: "系统环境", rows: environmentRows(colorScheme: colorScheme))
                infoSection(title: "硬件状态", rows: hardwareRows())
                infoSection(title: "网络（重点）", rows: networkRows(model: model))

                Section(header: Text("公网出口（唯一联网动作）"),
                        footer: Text("点下面的按钮才会联网：向 ipwho.is 发一次请求，显示服务器看到的你的出口 IP、国家、城市、ASN 和运营商。不点就不会联网。")) {
                    Button(action: { model.queryPublicIP() }) {
                        HStack {
                            Text(model.publicIPLoading ? "查询中…" : "查询公网出口 IP")
                            Spacer()
                            Image(systemName: "network")
                        }
                    }
                    .disabled(model.publicIPLoading)
                    Text(model.publicIPText)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                }

                Section(header: Text("授权区（点按钮逐项请求）"),
                        footer: Text("每一项都只在你点按后才请求授权。计数类项目只数数量，不读内容；剪贴板只看有没有，不读内容。")) {
                    permissionRow(id: "location", title: "位置", buttonTitle: "请求定位") { model.requestLocation() }
                    permissionRow(id: "photos", title: "相册数量", buttonTitle: "请求相册") { model.requestPhotos() }
                    permissionRow(id: "contacts", title: "通讯录数量", buttonTitle: "请求通讯录") { model.requestContacts() }
                    permissionRow(id: "calendar", title: "日历", buttonTitle: "请求日历") { model.requestCalendar() }
                    permissionRow(id: "reminders", title: "提醒事项", buttonTitle: "请求提醒") { model.requestReminders() }
                    permissionRow(id: "motion", title: "运动步数（今日）", buttonTitle: "请求运动") { model.requestMotion() }
                    permissionRow(id: "bluetooth", title: "蓝牙周边设备", buttonTitle: "请求蓝牙") { model.requestBluetooth() }
                    permissionRow(id: "cameraMic", title: "相机 / 麦克风授权状态", buttonTitle: "请求相机麦克风") { model.requestCameraAndMicrophone() }
                    permissionRow(id: "biometry", title: "Face ID / Touch ID 类型", buttonTitle: "查看") { model.checkBiometry() }
                    permissionRow(id: "clipboard", title: "剪贴板是否有内容", buttonTitle: "查看") { model.checkClipboard() }
                    permissionRow(id: "tracking", title: "跟踪授权与 IDFA", buttonTitle: "请求跟踪") { model.requestTracking() }
                }

                Section(header: Text("演示区：试探已安装 App"),
                        footer: Text("原理：本 App 在 Info.plist 里预先声明了这组 URL Scheme，再用 canOpenURL 逐个问系统有没有 App 能打开。只能知道装没装，读不到对方 App 的任何内容；未检测到也可能是对方改了 scheme，不等于一定没装。iOS 限制每个 App 最多声明 50 个。")) {
                    ForEach(makeRows(schemeProbeRows())) { row in
                        HStack {
                            Text(row.name)
                                .font(.footnote)
                            Spacer()
                            Text(row.value)
                                .font(.footnote)
                                .foregroundColor(row.value.hasPrefix("检测到") ? .orange : .secondary)
                        }
                    }
                }

                infoSection(title: "拿不到的（无公开接口）", rows: unreachableRows())
            }
            .navigationTitle("信息自测")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("刷新") {
                        refreshCount += 1
                        model.copiedHint = false
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("复制全部") {
                        UIPasteboard.general.string = buildAllText()
                        model.copiedHint = true
                    }
                }
            }
            .onAppear {
                UIDevice.current.isBatteryMonitoringEnabled = true
                UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            }
        }
        .navigationViewStyle(.stack)
    }

    @ViewBuilder
    func infoSection(title: String, rows: [(String, String)]) -> some View {
        Section(header: Text(title)) {
            ForEach(makeRows(rows)) { row in
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.name)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(row.value)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                }
                .padding(.vertical, 2)
            }
        }
    }

    @ViewBuilder
    func permissionRow(id: String, title: String, buttonTitle: String, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.body)
                Spacer()
                Button(buttonTitle, action: action)
                    .buttonStyle(.bordered)
            }
            Text(model.permissionResults[id] ?? "尚未请求")
                .font(.system(.footnote, design: .monospaced))
                .foregroundColor(.secondary)
                .textSelection(.enabled)
        }
        .padding(.vertical, 2)
    }

    func buildAllText() -> String {
        var parts: [String] = []
        parts.append("信息自测结果（\(dateText(Date()))）")
        parts.append(sectionText(title: "设备", rows: deviceRows()))
        parts.append(sectionText(title: "系统环境", rows: environmentRows(colorScheme: colorScheme)))
        parts.append(sectionText(title: "硬件状态", rows: hardwareRows()))
        parts.append(sectionText(title: "网络（重点）", rows: networkRows(model: model)))
        parts.append("【公网出口】\n\(model.publicIPText)")
        let permissionTitles: [(String, String)] = [
            ("location", "位置"),
            ("photos", "相册数量"),
            ("contacts", "通讯录数量"),
            ("calendar", "日历"),
            ("reminders", "提醒事项"),
            ("motion", "运动步数"),
            ("bluetooth", "蓝牙"),
            ("cameraMic", "相机/麦克风"),
            ("biometry", "生物识别"),
            ("clipboard", "剪贴板"),
            ("tracking", "跟踪与IDFA")
        ]
        var permissionLines: [String] = ["【授权区】"]
        for pair in permissionTitles {
            let result = model.permissionResults[pair.0] ?? "尚未请求"
            permissionLines.append("\(pair.1)：\(result)")
        }
        parts.append(permissionLines.joined(separator: "\n"))
        parts.append(sectionText(title: "演示区：试探已安装 App（只能知道装没装）", rows: schemeProbeRows()))
        parts.append(sectionText(title: "拿不到的（无公开接口）", rows: unreachableRows()))
        return parts.joined(separator: "\n\n")
    }

    func sectionText(title: String, rows: [(String, String)]) -> String {
        var lines: [String] = ["【\(title)】"]
        for pair in rows {
            lines.append("\(pair.0)：\(pair.1)")
        }
        return lines.joined(separator: "\n")
    }
}
