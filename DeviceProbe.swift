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
import CoreHaptics
import GameController
import PassKit
import UserNotifications
import DeviceCheck
import MetricKit
import CoreTelephony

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

    // 传感器实时数据（不用授权，CoreMotion 直接给）
    @Published var sensorText: String = "等待传感器数据…晃一下手机试试"
    @Published var altitudeText: String = "等待气压计数据…"
    @Published var notificationText: String = "查询中…"
    @Published var capabilityRows: [(String, String)] = [("加载中", "启动后计算…")]
    @Published var thirdRows: [(String, String)] = [("加载中", "启动后计算…")]

    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "deviceprobe.pathmonitor")

    private let locationManager = CLLocationManager()
    private let eventStore = EKEventStore()
    private let pedometer = CMPedometer()
    private var bluetoothManager: CBCentralManager?
    private var discoveredPeripherals: Set<UUID> = []
    private let motionManager = CMMotionManager()
    private let altimeter = CMAltimeter()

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
        startSensors()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self = self else { return }
            self.capabilityRows = computeSensorCapabilityRows()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self = self else { return }
                self.thirdRows = computeThirdBatchRows()
            }
        }
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let statusText: String
            switch settings.authorizationStatus {
            case .authorized:
                statusText = "已授权"
            case .denied:
                statusText = "已拒绝"
            case .notDetermined:
                statusText = "尚未请求"
            case .provisional:
                statusText = "临时授权"
            case .ephemeral:
                statusText = "临时（App Clip）"
            @unknown default:
                statusText = "未知"
            }
            DispatchQueue.main.async {
                self?.notificationText = statusText
            }
        }
    }

    func startSensors() {
        if motionManager.isDeviceMotionAvailable {
            motionManager.deviceMotionUpdateInterval = 0.5
            let sensorQueue = OperationQueue()
            sensorQueue.maxConcurrentOperationCount = 1
            motionManager.startDeviceMotionUpdates(to: sensorQueue) { [weak self] motion, _ in
                guard let self = self, let motion = motion else { return }
                let a = motion.userAcceleration
                let g = motion.gravity
                let r = motion.rotationRate
                let att = motion.attitude
                let mag = motion.magneticField.field
                let heading = motion.heading
                let text = String(
                    format: "用户加速度 (g)：x %.3f  y %.3f  z %.3f\n重力 (g)：x %.3f  y %.3f  z %.3f\n陀螺仪转速 (rad/s)：x %.3f  y %.3f  z %.3f\n姿态角 (°)：俯仰 %.1f  横滚 %.1f  偏航 %.1f\n磁场 (µT)：x %.1f  y %.1f  z %.1f\n罗盘朝向：%.1f°",
                    a.x, a.y, a.z,
                    g.x, g.y, g.z,
                    r.x, r.y, r.z,
                    att.pitch * 180 / Double.pi,
                    att.roll * 180 / Double.pi,
                    att.yaw * 180 / Double.pi,
                    mag.x, mag.y, mag.z,
                    heading
                )
                DispatchQueue.main.async {
                    self.sensorText = text
                }
            }
        } else {
            sensorText = "这台设备没有 DeviceMotion 传感器数据"
        }
        if CMAltimeter.isRelativeAltitudeAvailable() {
            altimeter.startRelativeAltitudeUpdates(to: .main) { [weak self] data, _ in
                guard let self = self, let data = data else { return }
                self.altitudeText = String(
                    format: "相对高度变化：%.2f 米\n气压：%.2f kPa",
                    data.relativeAltitude.doubleValue,
                    data.pressure.doubleValue
                )
            }
        } else {
            altitudeText = "这台设备没有气压计"
        }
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

func computeSensorCapabilityRows() -> [(String, String)] {
    let motion = CMMotionManager()
    let device = UIDevice.current
    let torch = AVCaptureDevice.default(for: .video)?.hasTorch ?? false
    let haptics = CHHapticEngine.capabilitiesForHardware()
    return [
        ("加速度计", yesNo(motion.isAccelerometerAvailable)),
        ("陀螺仪", yesNo(motion.isGyroAvailable)),
        ("磁力计（指南针）", yesNo(motion.isMagnetometerAvailable)),
        ("姿态融合 DeviceMotion", yesNo(motion.isDeviceMotionAvailable)),
        ("气压计（相对高度）", yesNo(CMAltimeter.isRelativeAltitudeAvailable())),
        ("计步器", yesNo(CMPedometer.isStepCountingAvailable())),
        ("距离估算", yesNo(CMPedometer.isDistanceAvailable())),
        ("楼层计数", yesNo(CMPedometer.isFloorCountingAvailable())),
        ("步速", yesNo(CMPedometer.isPaceAvailable())),
        ("接近传感器", device.userInterfaceIdiom == .phone ? "有（贴耳检测，开启监听后可读状态）" : "无或拿不到"),
        ("闪光灯", yesNo(torch)),
        ("触觉反馈 Taptic", yesNo(haptics.supportsHaptics)),
        ("触觉音频", yesNo(haptics.supportsAudio))
    ]
}

func extraEnvironmentRows() -> [(String, String)] {
    let app = UIApplication.shared
    let session = AVAudioSession.sharedInstance()
    let outputs = session.currentRoute.outputs.map { "\($0.portName)（\($0.portType.rawValue)）" }
    let inputs = session.currentRoute.inputs.map { "\($0.portName)（\($0.portType.rawValue)）" }
    let inputModes = UITextInputMode.activeInputModes.compactMap { $0.primaryLanguage }
    let controllers = GCController.controllers().map { $0.vendorName ?? "未知手柄" }
    let backgroundText: String
    switch app.backgroundRefreshStatus {
    case .available:
        backgroundText = "可用"
    case .denied:
        backgroundText = "用户关闭"
    case .restricted:
        backgroundText = "受限"
    @unknown default:
        backgroundText = "未知"
    }
    return [
        ("音频输出设备", outputs.isEmpty ? "无" : outputs.joined(separator: "、")),
        ("音频输入设备", inputs.isEmpty ? "无" : inputs.joined(separator: "、")),
        ("系统音量", "\(Int(session.outputVolume * 100))%"),
        ("其他 App 正在播放音频", yesNo(session.isOtherAudioPlaying)),
        ("已启用输入法语言", inputModes.isEmpty ? "拿不到" : inputModes.joined(separator: "、")),
        ("后台 App 刷新", backgroundText),
        ("连接的游戏手柄", controllers.isEmpty ? "无" : controllers.joined(separator: "、")),
        ("外接屏幕数量", "\(UIScreen.screens.count)"),
        ("引导式访问", yesNo(UIAccessibility.isGuidedAccessEnabled)),
        ("切换控制", yesNo(UIAccessibility.isSwitchControlRunning)),
        ("辅助触控", yesNo(UIAccessibility.isAssistiveTouchRunning)),
        ("反转颜色", yesNo(UIAccessibility.isInvertColorsEnabled)),
        ("字幕", yesNo(UIAccessibility.isClosedCaptioningEnabled)),
        ("朗读所选内容", yesNo(UIAccessibility.isSpeakSelectionEnabled)),
        ("朗读屏幕", yesNo(UIAccessibility.isSpeakScreenEnabled)),
        ("摇动撤销", yesNo(UIAccessibility.isShakeToUndoEnabled)),
        ("区分无颜色", yesNo(UIAccessibility.shouldDifferentiateWithoutColor)),
        ("自动播放视频预览", yesNo(UIAccessibility.isVideoAutoplayEnabled))
    ]
}

func appRows() -> [(String, String)] {
    let bundle = Bundle.main
    let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "未知"
    let build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "未知"
    var installText = "拿不到"
    if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
       let attrs = try? FileManager.default.attributesOfItem(atPath: docs.path),
       let created = attrs[.creationDate] as? Date {
        installText = dateText(created) + "（沙盒创建推算）"
    }
    return [
        ("本 App 名称", bundle.infoDictionary?["CFBundleDisplayName"] as? String ?? bundle.infoDictionary?["CFBundleName"] as? String ?? "未知"),
        ("Bundle ID", bundle.bundleIdentifier ?? "未知"),
        ("版本", "\(version)（\(build)）"),
        ("推算安装时间", installText),
        ("沙盒路径", NSHomeDirectory())
    ]
}

func debuggerAttached() -> Bool {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
    let result = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
    if result != 0 {
        return false
    }
    return (info.kp_proc.p_flag & P_TRACED) != 0
}

func thirdBatchRows(model: ProbeModel) -> [(String, String)] {
    return model.thirdRows.map { pair in
        if pair.0 == "通知授权状态" {
            return (pair.0, model.notificationText)
        }
        return pair
    }
}

func computeThirdBatchRows() -> [(String, String)] {
    let pasteboard = UIPasteboard.general
    let pasteboardTypes = pasteboard.types.isEmpty ? "无" : pasteboard.types.joined(separator: "、")
    let authContext = LAContext()
    var authError: NSError?
    let passcodeSet = authContext.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError)
    let biometryText: String
    switch authContext.biometryType {
    case .faceID:
        biometryText = "Face ID"
    case .touchID:
        biometryText = "Touch ID"
    case .opticID:
        biometryText = "Optic ID"
    case .none:
        biometryText = "无"
    @unknown default:
        biometryText = "未知"
    }
    let applePay = PKPaymentAuthorizationViewController.canMakePayments()
    let applePayCards = PKPaymentAuthorizationViewController.canMakePayments(
        usingNetworks: [.visa, .masterCard, .chinaUnionPay, .amex]
    )
    let fonts = UIFont.familyNames.sorted()
    let voices = AVSpeechSynthesisVoice.speechVoices()
    let voiceLanguages = Set(voices.map { $0.language }).sorted()
    let cameraTypes: [AVCaptureDevice.DeviceType] = [
        .builtInWideAngleCamera,
        .builtInUltraWideCamera,
        .builtInTelephotoCamera,
        .builtInTrueDepthCamera,
        .builtInLiDARDepthCamera
    ]
    let cameras = AVCaptureDevice.DiscoverySession(
        deviceTypes: cameraTypes,
        mediaType: .video,
        position: .unspecified
    ).devices.map { $0.localizedName }
    let jailbreakPaths = [
        "/Applications/Cydia.app",
        "/Applications/Sileo.app",
        "/Library/MobileSubstrate/MobileSubstrate.dylib",
        "/bin/bash",
        "/usr/sbin/sshd",
        "/etc/apt",
        "/private/var/lib/apt/"
    ]
    let jailbreakHits = jailbreakPaths.filter { FileManager.default.fileExists(atPath: $0) }
    #if targetEnvironment(simulator)
    let simulatorText = "是（模拟器）"
    #else
    let simulatorText = "否（真机）"
    #endif
    var safeAreaText = "拿不到"
    if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
       let window = scene.windows.first {
        let insets = window.safeAreaInsets
        safeAreaText = "上 \(Int(insets.top)) 下 \(Int(insets.bottom)) 左 \(Int(insets.left)) 右 \(Int(insets.right)) pt"
    }
    let hourTemplate = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: Locale.current) ?? ""
    let hourText = hourTemplate.contains("a") ? "12 小时制" : "24 小时制"
    let backgroundRemaining = UIApplication.shared.backgroundTimeRemaining
    let backgroundText = backgroundRemaining > 100000 ? "前台运行中（不限）" : "\(Int(backgroundRemaining)) 秒"
    return [
        ("剪贴板变更计数", "\(pasteboard.changeCount)（复制一次加一，不用读内容就能监测）"),
        ("剪贴板内容类型", pasteboardTypes),
        ("剪贴板有文字/图片/链接", "\(yesNo(pasteboard.hasStrings)) / \(yesNo(pasteboard.hasImages)) / \(yesNo(pasteboard.hasURLs))"),
        ("锁屏密码", passcodeSet ? "已设置" : "未设置或拿不到"),
        ("生物识别类型", biometryText),
        ("Apple Pay 可用", yesNo(applePay)),
        ("Apple Pay 已绑卡", yesNo(applePayCards) + "（只知道绑没绑，不知道卡号）"),
        ("通知授权状态", "查询中…"),
        ("后台剩余时间", backgroundText),
        ("本 App 可用内存", byteText(Int64(os_proc_available_memory()))),
        ("已安装字体族数量", "\(fonts.count)（字体列表是强设备指纹）"),
        ("字体列表（前 30 个）", fonts.prefix(30).joined(separator: "、")),
        ("语音合成声音数量", "\(voices.count)，语言 \(voiceLanguages.count) 种"),
        ("硬件键盘", GCKeyboard.coalesced != nil ? "已连接" : "未连接"),
        ("鼠标", GCMouse.current != nil ? "已连接" : "未连接"),
        ("摄像头清单", cameras.isEmpty ? "拿不到" : cameras.joined(separator: "、")),
        ("越狱痕迹试探", jailbreakHits.isEmpty ? "未发现常见越狱文件" : "发现：" + jailbreakHits.joined(separator: "、")),
        ("模拟器", simulatorText),
        ("调试器附加", yesNo(debuggerAttached())),
        ("App Attest 真机证明", DCAppAttestService.shared.isSupported ? "支持" : "不支持"),
        ("eSIM 支持", CTCellularPlanProvisioning().supportsCellularPlan() ? "支持" : "不支持或拿不到"),
        ("安全区边距", safeAreaText),
        ("时间制式", hourText),
        ("度量衡", "\(Locale.current.measurementSystem.identifier)"),
        ("MetricKit 性能报告数", "\(MXMetricManager.shared.pastPayloads.count)"),
        ("MetricKit 诊断报告数", "\(MXMetricManager.shared.pastDiagnosticPayloads.count)")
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

// MARK: - App 探测（URL Scheme 试探，50 个）
// 原理：App 在 Info.plist 的 LSApplicationQueriesSchemes 里预先声明 scheme（iOS 上限 50 个），
// 再用 canOpenURL 逐个问系统「这个 scheme 有没有 App 能打开」。
// 重要：未在 Info.plist 白名单声明的 scheme，canOpenURL 一律返回 false（与装没装无关）；
// 已声明但未检测到，也可能是对方 App 改了 scheme，不等于一定没装。
// 只能知道装没装，读不到对方 App 的任何内容。

struct ProbeAppInfo {
    let name: String
    let scheme: String
    let category: String
}

let probeApps: [ProbeAppInfo] = [
    ProbeAppInfo(name: "Telegram", scheme: "tg", category: "境外社交"),
    ProbeAppInfo(name: "YouTube", scheme: "youtube", category: "境外社交"),
    ProbeAppInfo(name: "X (Twitter)", scheme: "twitter", category: "境外社交"),
    ProbeAppInfo(name: "Instagram", scheme: "instagram", category: "境外社交"),
    ProbeAppInfo(name: "Shadowrocket", scheme: "shadowrocket", category: "代理/VPN"),
    ProbeAppInfo(name: "Quantumult X", scheme: "quantumult-x", category: "代理/VPN"),
    ProbeAppInfo(name: "Clash", scheme: "clash", category: "代理/VPN"),
    ProbeAppInfo(name: "ChatGPT", scheme: "chatgpt", category: "AI"),
    ProbeAppInfo(name: "Claude", scheme: "claude", category: "AI"),
    ProbeAppInfo(name: "微信", scheme: "weixin", category: "国内社交"),
    ProbeAppInfo(name: "QQ", scheme: "mqq", category: "国内社交"),
    ProbeAppInfo(name: "支付宝", scheme: "alipays", category: "支付金融"),
    ProbeAppInfo(name: "淘宝", scheme: "taobao", category: "电商"),
    ProbeAppInfo(name: "哔哩哔哩", scheme: "bilibili", category: "视频"),
    ProbeAppInfo(name: "微博", scheme: "sinaweibo", category: "国内社交"),
    ProbeAppInfo(name: "小红书", scheme: "xhsdiscover", category: "国内社交"),
    ProbeAppInfo(name: "Soul", scheme: "soulapp", category: "交友"),
    ProbeAppInfo(name: "探探", scheme: "tantanapp", category: "交友"),
    ProbeAppInfo(name: "快手", scheme: "kwai", category: "视频"),
    ProbeAppInfo(name: "抖音", scheme: "snssdk1128", category: "视频"),
    ProbeAppInfo(name: "国家反诈中心", scheme: "gjfzzx", category: "政务"),
    ProbeAppInfo(name: "Bybit", scheme: "bybitapp", category: "加密货币"),
    ProbeAppInfo(name: "欧易 OKX", scheme: "okx", category: "加密货币"),
    ProbeAppInfo(name: "币安 Binance", scheme: "binance", category: "加密货币"),
    ProbeAppInfo(name: "Google", scheme: "google", category: "境外工具"),
    ProbeAppInfo(name: "WhatsApp", scheme: "whatsapp", category: "境外社交"),
    ProbeAppInfo(name: "Facebook", scheme: "fb", category: "境外社交"),
    ProbeAppInfo(name: "Messenger", scheme: "fb-messenger", category: "境外社交"),
    ProbeAppInfo(name: "TikTok", scheme: "snssdk1233", category: "境外社交"),
    ProbeAppInfo(name: "Netflix", scheme: "nflx", category: "境外视频"),
    ProbeAppInfo(name: "Spotify", scheme: "spotify", category: "境外音乐"),
    ProbeAppInfo(name: "Gmail", scheme: "googlegmail", category: "境外工具"),
    ProbeAppInfo(name: "Chrome", scheme: "googlechrome", category: "境外工具"),
    ProbeAppInfo(name: "百度", scheme: "baiduboxapp", category: "国内工具"),
    ProbeAppInfo(name: "京东", scheme: "openjd", category: "电商"),
    ProbeAppInfo(name: "拼多多", scheme: "pinduoduo", category: "电商"),
    ProbeAppInfo(name: "美团", scheme: "imeituan", category: "生活"),
    ProbeAppInfo(name: "饿了么", scheme: "eleme", category: "生活"),
    ProbeAppInfo(name: "滴滴出行", scheme: "diditaxi", category: "生活"),
    ProbeAppInfo(name: "高德地图", scheme: "iosamap", category: "地图"),
    ProbeAppInfo(name: "百度地图", scheme: "baidumap", category: "地图"),
    ProbeAppInfo(name: "网易云音乐", scheme: "orpheus", category: "音乐"),
    ProbeAppInfo(name: "QQ音乐", scheme: "qqmusic", category: "音乐"),
    ProbeAppInfo(name: "知乎", scheme: "zhihu", category: "国内社交"),
    ProbeAppInfo(name: "豆瓣", scheme: "douban", category: "国内社交"),
    ProbeAppInfo(name: "闲鱼", scheme: "fleamarket", category: "电商"),
    ProbeAppInfo(name: "转转", scheme: "zhuanzhuan", category: "电商"),
    ProbeAppInfo(name: "招商银行", scheme: "cmbmobilebank", category: "支付金融"),
    ProbeAppInfo(name: "工商银行", scheme: "icbciphone", category: "支付金融"),
    ProbeAppInfo(name: "中国银行", scheme: "bocmbci", category: "支付金融"),
]

func probeResults() -> [(ProbeAppInfo, Bool)] {
    return probeApps.map { app in
        var detected = false
        if let url = URL(string: "\(app.scheme)://") {
            detected = UIApplication.shared.canOpenURL(url)
        }
        return (app, detected)
    }
}

func schemeProbeRows() -> [(String, String)] {
    return probeResults().map { pair in
        ("[\(pair.0.category)] \(pair.0.name)（\(pair.0.scheme)://）",
         pair.1 ? "检测到（大概率已安装）" : "未检测到（没装，或对方改了 scheme）")
    }
}

// 探测总结：按敏感类别汇总，供「分析」区引用
func probeSummaryRows() -> [(String, String)] {
    let results = probeResults()
    let detected = results.filter { $0.1 }.map { $0.0 }
    func names(in category: String) -> [String] {
        detected.filter { $0.category == category }.map { $0.name }
    }
    func line(_ category: String, _ note: String) -> String {
        let list = names(in: category)
        if list.isEmpty { return "未检测到。\(note)" }
        return "检测到 \(list.count) 个：\(list.joined(separator: "、"))。\(note)"
    }
    let sensitive = ["代理/VPN", "境外社交", "加密货币", "AI", "交友"]
    let sensitiveHit = detected.filter { sensitive.contains($0.category) }
    let conclusion: String
    if sensitiveHit.isEmpty {
        conclusion = "50 个里检测到 \(detected.count) 个，敏感类（代理/VPN、境外社交、加密货币、AI、交友）一个都没检测到——在别的 App 眼里，这台手机的画像比较「干净」。注意：没检测到不等于没装，对方改了 scheme 也会漏。"
    } else {
        let byCat = sensitive.map { cat -> String in
            let list = names(in: cat)
            return list.isEmpty ? "" : "\(cat)：\(list.joined(separator: "、"))"
        }.filter { !$0.isEmpty }.joined(separator: "；")
        conclusion = "50 个里检测到 \(detected.count) 个，其中敏感类 \(sensitiveHit.count) 个（\(byCat)）。任何 App 只要在 Info.plist 里声明同样的 scheme，不用你授权就能拼出这份清单——这就是有些 App 能判断你用没用代理、玩不玩币、装没装境外社交的原理。没检测到的不等于没装（对方可能改了 scheme）。"
    }
    return [
        ("App 探测总结", conclusion),
        ("代理/VPN 类", line("代理/VPN", "装了代理工具本身就是强信号，配合 utun 隧道判定，基本坐实开着代理。")),
        ("境外社交类", line("境外社交", "境外社交/视频 App 的有无，是风控和画像的常用特征。")),
        ("加密货币类", line("加密货币", "交易所 App 是金融风控的敏感特征。")),
        ("AI 类", line("AI", "境外 AI App 说明在用境外 AI 服务。")),
        ("交友类", line("交友", "交友 App 属于隐私敏感类。")),
        ("全部检测到", detected.isEmpty ? "50 个一个都没检测到" : detected.map { $0.name }.joined(separator: "、"))
    ]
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

// MARK: - 分析

func analysisRows(model: ProbeModel) -> [(String, String)] {
    let interfaces = allInterfaces()
    let utun = interfaces.filter { $0.name.hasPrefix("utun") && $0.family == "IPv4" }
    let vpnText: String
    if let first = utun.first {
        vpnText = "开着（\(first.name)=\(first.address)）。任何 App 不用授权就能看到这条隧道，住宅出口也藏不住它，只能骗过服务器端的 IP 检查。"
    } else {
        vpnText = "没检测到 utun 隧道，App 看不到 VPN 痕迹（服务器仍能看出口 IP）。"
    }

    var chinaSignals: [String] = []
    let tz = TimeZone.current.identifier
    if tz.hasPrefix("Asia/Shanghai") || tz.hasPrefix("Asia/Chongqing") || tz.hasPrefix("Asia/Urumqi") || tz.hasPrefix("Asia/Harbin") {
        chinaSignals.append("时区 \(tz)")
    }
    if Locale.preferredLanguages.first?.hasPrefix("zh") == true {
        chinaSignals.append("首选语言中文")
    }
    let inputLanguages = UITextInputMode.activeInputModes.compactMap { $0.primaryLanguage }
    if inputLanguages.contains(where: { $0.hasPrefix("zh") }) {
        chinaSignals.append("启用了中文输入法")
    }
    if Locale.current.region?.identifier == "CN" {
        chinaSignals.append("区域设置 CN")
    }
    let storefront = SKPaymentQueue.default().storefront?.countryCode ?? ""
    if storefront == "CHN" {
        chinaSignals.append("App Store 中国区")
    }
    let fontFamilies = UIFont.familyNames
    let chineseFonts = fontFamilies.filter { $0.contains("PingFang") || $0.contains("Heiti") || $0.contains("Songti") || $0.contains("Kaiti") }
    if !chineseFonts.isEmpty {
        chinaSignals.append("装有中文字体（\(chineseFonts.joined(separator: "、"))）")
    }
    let chinaLevel: String
    if chinaSignals.count >= 4 {
        chinaLevel = "强"
    } else if chinaSignals.count >= 2 {
        chinaLevel = "中"
    } else {
        chinaLevel = "弱"
    }
    let chinaText = "\(chinaSignals.count) 项（\(chinaLevel)）：\(chinaSignals.isEmpty ? "无" : chinaSignals.joined(separator: "；"))。这就是 Claude 那类探针在手机端拼的东西——不用定位，信号够多就能判定中国用户，VPN 换出口也改不掉这些本地信号。"

    let screen = UIScreen.main
    let fingerprintText = "机型标识 + 屏幕 \(Int(screen.bounds.width))×\(Int(screen.bounds.height))pt @\(screen.scale) + \(fontFamilies.count) 个字体族 + 存储容量 + 电池状态，组合起来在同型号手机里也很难撞车。IDFV 对同一开发者的 App 长期不变，删 App 重装会换；IDFA 要你点允许跟踪才有值。"

    let attText: String
    switch ATTrackingManager.trackingAuthorizationStatus {
    case .authorized:
        attText = "已允许跟踪，IDFA 可被读取，跨 App 追踪的门开着。"
    case .denied:
        attText = "已拒绝跟踪，IDFA 是一串零，跨 App 追踪被堵。"
    case .restricted:
        attText = "跟踪受限，IDFA 不可用。"
    case .notDetermined:
        attText = "还没问过跟踪授权，IDFA 目前是一串零。"
    @unknown default:
        attText = "跟踪状态未知。"
    }

    let locationStatus = CLLocationManager().authorizationStatus
    let locationText: String
    switch locationStatus {
    case .authorizedAlways:
        locationText = "本 App 有始终定位权限（演示用，别的 App 拿到这个就能后台追踪）。"
    case .authorizedWhenInUse:
        locationText = "本 App 有使用期间定位权限。"
    case .denied, .restricted:
        locationText = "本 App 定位被拒。"
    case .notDetermined:
        locationText = "本 App 还没请求定位。"
    @unknown default:
        locationText = "定位状态未知。"
    }

    let sensorText = "加速度、陀螺仪、磁力计、气压计全部不用授权，任何 App 打开就能读，能推步态、活动状态、楼层和朝向。步数和活动类型才需要运动授权。"
    let clipboardText = "剪贴板变更计数现在是 \(UIPasteboard.general.changeCount)。App 不用读内容，光盯这个数字就知道你刚复制过东西；真读内容时 iOS 会弹提示。"
    let overallText = "不用任何授权，一个普通 App 已经能拼出：机型、系统、屏幕、时区语言输入法、字体指纹、VPN 是否开着、局域网 IP、传感器实时数据。再拿到定位/相册/通讯录任意一项，画像就完整了。防线在授权弹窗那一关：不熟的 App 定位给「使用期间」、相册给「有限访问」、跟踪一律拒绝。"

    var rows: [(String, String)] = [
        ("VPN 是否暴露", vpnText),
        ("中国用户信号", chinaText),
        ("设备指纹强度", fingerprintText),
        ("跨 App 跟踪", attText),
        ("定位权限", locationText),
        ("传感器暴露", sensorText),
        ("剪贴板监测", clipboardText)
    ]
    rows.append(contentsOf: probeSummaryRows())
    rows.append(("总评", overallText))
    return rows
}

// MARK: - 界面（五菜单 TabView）

@main
struct DeviceProbeApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

struct ContentView: View {
    @StateObject private var model = ProbeModel()
    @Environment(\.colorScheme) private var colorScheme
    @State private var refreshCount = 0
    @State private var copiedHint = ""

    var body: some View {
        TabView {
            page(title: "总览", icon: "gauge", copyText: overviewText) { overviewContent }
            page(title: "设备", icon: "iphone", copyText: deviceText) { deviceContent }
            page(title: "网络", icon: "network", copyText: networkText) { networkContent }
            page(title: "探测", icon: "magnifyingglass", copyText: probeText) { probeContent }
            page(title: "权限", icon: "lock.shield", copyText: permissionText) { permissionContent }
        }
        .onAppear {
            UIDevice.current.isBatteryMonitoringEnabled = true
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        }
    }

    @ViewBuilder
    func page<Content: View>(title: String, icon: String, copyText: @escaping () -> String, @ViewBuilder content: () -> Content) -> some View {
        NavigationView {
            List {
                if !copiedHint.isEmpty {
                    Section { Text(copiedHint).font(.footnote).foregroundColor(.orange) }
                }
                content()
            }
            .navigationTitle("信息自测 · \(title)")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("刷新") { refreshCount += 1; copiedHint = "" }
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button("复制本页") {
                        UIPasteboard.general.string = copyText()
                        copiedHint = "已复制「\(title)」本页。含隐私信息，粘贴给别人前先想清楚。"
                    }
                    Button("复制全部") {
                        UIPasteboard.general.string = buildAllText()
                        copiedHint = "已复制全部结果。含位置、出口 IP 等信息，粘贴给别人前先想清楚。"
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
        .tabItem { Label(title, systemImage: icon) }
    }

    // MARK: 总览
    @ViewBuilder var overviewContent: some View {
        Section(header: Text("说明"),
                footer: Text("本 App 默认不联网。唯一联网动作在「网络」页公网出口，必须手动点按。已刷新 \(refreshCount) 次。")) {
            Text("底部五菜单：总览 / 设备 / 网络 / 探测 / 权限。每页可复制本页，右上角可复制全部。")
                .font(.footnote).foregroundColor(.secondary)
        }
        infoSection(title: "分析（结论）", rows: analysisRows(model: model))
    }

    // MARK: 设备
    @ViewBuilder var deviceContent: some View {
        infoSection(title: "设备", rows: deviceRows())
        infoSection(title: "系统环境", rows: environmentRows(colorScheme: colorScheme))
        infoSection(title: "硬件状态", rows: hardwareRows())
        Section(header: Text("传感器（实时，不用授权）"),
                footer: Text("加速度、陀螺仪、磁力计、气压计不用授权就能读，晃一下手机数字实时变。")) {
            Text(model.sensorText).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
            Text(model.altitudeText).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
        }
        infoSection(title: "传感器与硬件能力", rows: model.capabilityRows)
        infoSection(title: "音频、输入法与更多环境", rows: extraEnvironmentRows())
        infoSection(title: "本 App 自身", rows: appRows())
        infoSection(title: "第三批：不用授权的检测项", rows: thirdBatchRows(model: model))
    }

    // MARK: 网络
    @ViewBuilder var networkContent: some View {
        infoSection(title: "网络（重点）", rows: networkRows(model: model))
        Section(header: Text("公网出口（唯一联网动作）"),
                footer: Text("点按钮才会联网：向 ipwho.is 发一次请求，显示出口 IP、国家、城市、ASN 和运营商。不点不联网。")) {
            Button(action: { model.queryPublicIP() }) {
                HStack { Text(model.publicIPLoading ? "查询中…" : "查询公网出口 IP"); Spacer(); Image(systemName: "network") }
            }.disabled(model.publicIPLoading)
            Text(model.publicIPText).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
        }
    }

    // MARK: 探测（50 App 按类分组）
    var probeGroups: [(String, [String])] {
        [("代理/VPN", ["代理/VPN"]),
         ("境外社交", ["境外社交", "境外视频", "境外音乐", "境外工具"]),
         ("加密货币", ["加密货币"]),
         ("AI", ["AI"]),
         ("交友", ["交友"]),
         ("国内常用", ["国内社交", "支付金融", "电商", "视频", "政务", "国内工具", "生活", "地图", "音乐"])]
    }

    @ViewBuilder var probeContent: some View {
        Section(header: Text("说明"),
                footer: Text("原理：Info.plist 白名单声明 50 个 URL Scheme（iOS 上限），canOpenURL 逐个试探。未声明的一律 false；已声明未检测到也可能是对方改了 scheme，不等于没装。只能知道装没装。")) {
            Text("共 50 个，按类分组。检测到标橙色。").font(.footnote).foregroundColor(.secondary)
        }
        ForEach(Array(probeGroups.enumerated()), id: \.offset) { _, group in
            let items = probeResults().filter { group.1.contains($0.0.category) }
            Section(header: Text("\(group.0)（\(items.filter { $0.1 }.count)/\(items.count) 检测到）")) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, pair in
                    HStack {
                        Text("\(pair.0.name)（\(pair.0.scheme)://）").font(.footnote)
                        Spacer()
                        Text(pair.1 ? "检测到" : "未检测到")
                            .font(.footnote)
                            .foregroundColor(pair.1 ? .orange : .secondary)
                    }
                }
            }
        }
    }

    // MARK: 权限
    @ViewBuilder var permissionContent: some View {
        Section(header: Text("授权区（点按钮逐项请求）"),
                footer: Text("每一项只在点按后请求。计数类只数数量不读内容；剪贴板只看有没有。")) {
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
        infoSection(title: "拿不到的（无公开接口）", rows: unreachableRows())
    }

    // MARK: 通用行
    @ViewBuilder
    func infoSection(title: String, rows: [(String, String)]) -> some View {
        Section(header: Text(title)) {
            ForEach(makeRows(rows)) { row in
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.name).font(.caption).foregroundColor(.secondary)
                    Text(row.value).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                }.padding(.vertical, 2)
            }
        }
    }

    @ViewBuilder
    func permissionRow(id: String, title: String, buttonTitle: String, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack { Text(title); Spacer(); Button(buttonTitle, action: action).buttonStyle(.bordered) }
            Text(model.permissionResults[id] ?? "尚未请求")
                .font(.system(.footnote, design: .monospaced)).foregroundColor(.secondary).textSelection(.enabled)
        }.padding(.vertical, 2)
    }

    // MARK: 复制文本
    func sectionText(title: String, rows: [(String, String)]) -> String {
        (["【\(title)】"] + rows.map { "\($0.0)：\($0.1)" }).joined(separator: "\n")
    }
    func overviewText() -> String {
        "信息自测 · 总览（\(dateText(Date()))）\n\n" + sectionText(title: "分析（结论）", rows: analysisRows(model: model))
    }
    func deviceText() -> String {
        ["信息自测 · 设备（\(dateText(Date()))）",
         sectionText(title: "设备", rows: deviceRows()),
         sectionText(title: "系统环境", rows: environmentRows(colorScheme: colorScheme)),
         sectionText(title: "硬件状态", rows: hardwareRows()),
         "【传感器（实时）】\n\(model.sensorText)\n\(model.altitudeText)",
         sectionText(title: "传感器与硬件能力", rows: model.capabilityRows),
         sectionText(title: "音频、输入法与更多环境", rows: extraEnvironmentRows()),
         sectionText(title: "本 App 自身", rows: appRows()),
         sectionText(title: "第三批：不用授权的检测项", rows: thirdBatchRows(model: model))
        ].joined(separator: "\n\n")
    }
    func networkText() -> String {
        ["信息自测 · 网络（\(dateText(Date()))）",
         sectionText(title: "网络（重点）", rows: networkRows(model: model)),
         "【公网出口】\n\(model.publicIPText)"].joined(separator: "\n\n")
    }
    func probeText() -> String {
        var parts = ["信息自测 · App 探测 50 个（\(dateText(Date()))）"]
        for group in probeGroups {
            let items = probeResults().filter { group.1.contains($0.0.category) }
            let rows = items.map { ("[\($0.0.category)] \($0.0.name)（\($0.0.scheme)://）", $0.1 ? "检测到（大概率已安装）" : "未检测到（没装，或对方改了 scheme）") }
            parts.append(sectionText(title: group.0, rows: rows))
        }
        parts.append(sectionText(title: "探测总结", rows: probeSummaryRows()))
        return parts.joined(separator: "\n\n")
    }
    func permissionText() -> String {
        let titles: [(String, String)] = [("location","位置"),("photos","相册数量"),("contacts","通讯录数量"),("calendar","日历"),("reminders","提醒事项"),("motion","运动步数"),("bluetooth","蓝牙"),("cameraMic","相机/麦克风"),("biometry","生物识别"),("clipboard","剪贴板"),("tracking","跟踪与IDFA")]
        var lines = ["信息自测 · 权限（\(dateText(Date()))）", "", "【授权区】"]
        for pair in titles { lines.append("\(pair.1)：\(model.permissionResults[pair.0] ?? "尚未请求")") }
        lines.append("")
        lines.append(sectionText(title: "拿不到的（无公开接口）", rows: unreachableRows()))
        return lines.joined(separator: "\n")
    }
    func buildAllText() -> String {
        [overviewText(), probeText(), deviceText(), networkText(), permissionText()].joined(separator: "\n\n")
    }
}
