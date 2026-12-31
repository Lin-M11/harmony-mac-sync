import Foundation
import SwiftUI
import AppKit
import IOBluetooth
import ServiceManagement

/// 界面状态与引擎之间的那一层。
///
/// 引擎（Sync / MnsServer）的委托回调都落在主 RunLoop 上，这里的方法也都在主线程调，
/// 所以直接改 @Published 即可，不额外加隔离标注。
final class AppModel: ObservableObject {
    static let shared = AppModel()
    // HFP 仍需实验构建，并且每次启动都由用户主动打开。
    #if HFP_ALERTS
    static let callsAvailable = true
    #else
    static let callsAvailable = false
    #endif

    enum LinkState { case off, connecting, connected }

    struct PairedDevice: Identifiable, Hashable {
        let address: String
        let name: String
        var id: String { address }
    }

    // MARK: 界面状态

    @Published private(set) var smsLink: LinkState = .off
    @Published private(set) var callState: CallMonitor.State = .off
    let calls = CallMonitor()

    var link: LinkState {
        if smsLink == .connected || callState == .listening { return .connected }
        if smsLink == .connecting || callState == .connecting || callState == .retrying { return .connecting }
        return .off
    }

    var callHint: String {
        switch callState {
        case .off: return "来电时在 Mac 上提示"
        case .connecting: return "正在连接通话服务…"
        case .listening: return "已连接 · 响铃时提醒"
        case .retrying: return "未连接 · 等待重试"
        case .paused: return "未连接 · 已暂停重试"
        case .sleeping: return "等待 Mac 唤醒"
        }
    }

    @Published private(set) var recent: [StoredMessage] = []
    @Published private(set) var totalCount = 0
    @Published private(set) var inbox = InboxState()
    @Published var inboxError = false
    @Published private(set) var lastSyncAt: Date?
    @Published private(set) var refreshing = false
    @Published var preview = SMSPreview.saved {
        didSet {
            UserDefaults.standard.set(preview.rawValue, forKey: SMSPreview.key)
            sync?.preview = preview
        }
    }

    var smsHint: String {
        if refreshing { return "正在刷新收件箱…" }
        switch smsLink {
        case .off: return "收到新短信时同步到 Mac"
        case .connecting: return "正在连接手机…"
        case .connected:
            guard let lastSyncAt else { return "正在读取收件箱…" }
            let today = Calendar.current.isDateInToday(lastSyncAt)
            return "上次同步 " + lastSyncAt.formatted(date: today ? .omitted : .numeric, time: today ? .standard : .omitted)
        }
    }
    @Published private(set) var pairedDevices: [PairedDevice] = []
    @Published private(set) var deviceName = ""
    @Published private(set) var smsMonitoring = false
    @Published private(set) var callMonitoring = false
    @Published private(set) var launchAtLogin = false
    @Published var statusNote = ""
    /// 面板切成设备列表：首次连接，或用户主动点「连接手机…」
    @Published var picking = false

    /// 还没选过手机
    var needsSetup: Bool { deviceAddress.isEmpty }

    /// 当前选中的手机地址，供设备列表标出选中项
    var chosenAddress: String { deviceAddress }

    var statusText: String {
        if needsSetup { return "尚未连接手机" }
        switch link {
        case .connected: return "链路已建立"
        case .connecting: return "正在建立链路…"
        case .off: return "链路未建立"
        }
    }

    /// 面板头部的标题：选了手机就报手机名
    var titleText: String {
        if needsSetup { return "未连接手机" }
        return deviceName.isEmpty ? "鸿蒙短信同步" : deviceName
    }

    /// 状态指示的短标签
    var stateLabel: String {
        if needsSetup { return "未连接" }
        if callMonitoring && smsLink == .connected && callState != .listening { return "仅短信" }
        if smsMonitoring && smsLink != .connected && callState == .listening { return "仅通话" }
        switch link {
        case .connected: return "已连接"
        case .connecting: return "连接中"
        case .off: return "未连接"
        }
    }

    var stateChip: StateChip.Kind {
        if needsSetup { return .off }
        switch link {
        case .connected: return .on
        case .connecting: return .wait
        case .off: return .off
        }
    }

    var menuBarImage: NSImage {
        let name = link == .connected ? "MenuBarIconTemplate" : "MenuBarIconOffTemplate"
        if let img = NSImage(named: name) {
            img.isTemplate = true
            return img
        }
        return NSImage(systemSymbolName: "antenna.radiowaves.left.and.right",
                       accessibilityDescription: "鸿蒙短信同步") ?? NSImage()
    }

    // MARK: 私有

    private(set) var store: Store?
    private var sync: Sync?
    private var smsDevice: (String) -> MAPDevice? = { IOBluetoothDevice(addressString: $0) }
    private var mns: MnsServer?
    private var sleeping = false
    private var deviceAddress = ""
    private var channelID: BluetoothRFCOMMChannelID = CHANNEL_DEFAULT

    private enum Key {
        static let sms = "smsMonitoring"
        static let address = "deviceAddress"
        static let channel = "deviceChannel"
    }

    #if REGRESSION
    /// 离线界面验收。绕过偏好加载、蓝牙连接、配对扫描和开机项查询。
    init(sample: Store, device: MAPDevice? = nil, alerts: Bool = false) {
        smsDevice = { _ in device }
        calls.changed = { [weak self] state in self?.callState = state }
        deviceAddress = "00-00-00-00-00-01"
        deviceName = "示例手机"
        store = sample
        calls.useStore(sample)
        refresh(forceInbox: true)
        callMonitoring = alerts
        smsMonitoring = device != nil
        if smsMonitoring { start() }
    }
    #endif

    private init() {
        calls.changed = { [weak self] state in self?.callState = state }
        deviceAddress = UserDefaults.standard.string(forKey: Key.address) ?? ""
        if !needsSetup {
            store = Store.open(address: deviceAddress, previous: deviceAddress)
            if store == nil { statusNote = "短信数据库打开失败，请重新选择手机" }
        }
        calls.useStore(store)
        let saved = UserDefaults.standard.integer(forKey: Key.channel)
        if let id = UInt8(exactly: saved), id > 0 { channelID = id }
        smsMonitoring = UserDefaults.standard.bool(forKey: Key.sms)
        refreshLaunchAtLogin()

        if !deviceAddress.isEmpty, let d = IOBluetoothDevice(addressString: deviceAddress) {
            deviceName = d.name ?? deviceAddress
        }
        refresh(forceInbox: true)

        // 选过手机、开关也开着，开机就把链路接上
        if !needsSetup && smsMonitoring { start() }
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    // MARK: 开关

    func setSmsMonitoring(_ on: Bool) {
        smsMonitoring = on
        UserDefaults.standard.set(on, forKey: Key.sms)
        if on { start() } else { stop() }
    }

    func retryAlerts() {
        guard Self.callsAvailable, callMonitoring else { return }
        calls.retryNow()
    }

    func setCallMonitoring(_ on: Bool) {
        guard Self.callsAvailable else { return }
        callMonitoring = on
        // 仅本次启动生效，不读取或改写 V1.3 的通话开关。
        if on { startCalls() } else { calls.stop() }
    }

    private func startCalls() {
        guard !needsSetup else { picking = true; return }
        guard let device = IOBluetoothDevice(addressString: deviceAddress) else {
            setCallMonitoring(false)
            statusNote = "找不到通话设备"
            return
        }
        calls.start(device)
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            statusNote = "开机自启没设上：\(error.localizedDescription)"
        }
        refreshLaunchAtLogin()
    }

    func refreshLaunchAtLogin() {
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: 连接

    func scanPairedDevices() {
        pairedDevices = Self.pairedDevices()
    }

    func chooseDevice(_ d: PairedDevice) {
        guard let next = Store.open(address: d.address, previous: deviceAddress) else {
            picking = false
            statusNote = "无法打开该设备的数据库"
            return
        }
        let enableSMS = needsSetup || smsMonitoring || !callMonitoring
        callMonitoring = false
        CodeClipboard.shared.clearIfOwned()
        stop()
        calls.stop()
        PhoneWindowController.shared.close()
        store = next
        calls.useStore(next)
        inbox = InboxState()
        inboxError = false
        lastSyncAt = nil
        deviceAddress = d.address
        deviceName = d.name
        UserDefaults.standard.set(d.address, forKey: Key.address)
        channelID = CHANNEL_DEFAULT
        if let dev = IOBluetoothDevice(addressString: d.address) {
            channelID = Self.mapChannel(for: dev)
        }
        UserDefaults.standard.set(Int(channelID), forKey: Key.channel)
        picking = false
        statusNote = ""
        refresh(forceInbox: true)
        setSmsMonitoring(enableSMS)
    }

    /// 断开：关掉通道，开关也跟着落下来（这个开关就是「要不要连着」）。
    func disconnect() {
        setCallMonitoring(false)
        smsMonitoring = false
        UserDefaults.standard.set(false, forKey: Key.sms)
        stop()
    }

    private func start() {
        guard !deviceAddress.isEmpty else { picking = true; return }
        guard sync == nil else { return }
        guard let store else {
            statusNote = "请重新选择手机以打开短信数据库"
            smsMonitoring = false
            UserDefaults.standard.set(false, forKey: Key.sms)
            return
        }
        guard let device = smsDevice(deviceAddress) else {
            smsLink = .off
            statusNote = "找不到手机，请重新选择"
            smsMonitoring = false
            UserDefaults.standard.set(false, forKey: Key.sms)
            return
        }

        smsLink = .connecting
        lastSyncAt = nil
        statusNote = ""

        let s = Sync(store: store, device: device, channelID: channelID, once: false)
        s.preview = preview
        s.onLinkChange = { [weak self, weak s] up in
            self?.onMain { [weak self, weak s] in
                guard let self, let s, self.sync === s else { return }
                self.smsLink = up ? .connected : .connecting
                if !up { self.refreshing = false }
                self.statusNote = up ? "" : "短信已断开，正在重连…"
            }
        }
        s.onPoll = { [weak self, weak s] result in
            self?.onMain { [weak self, weak s] in
                guard let self, let s, self.sync === s else { return }
                self.refreshing = false
                switch result {
                case .success:
                    self.lastSyncAt = Date()
                    self.statusNote = ""
                case .incomplete: self.statusNote = "手机分页受限，历史可能不全"
                case .invalidListing: self.statusNote = "列表读取失败，稍后重试"
                case .writeFailed: self.statusNote = "保存失败，稍后重试"
                }
                self.refresh()
            }
        }
        sync = s
        s.start()

        // 事件订阅是秒级延迟那条路：手机推来事件就立刻拉一次
        if mnsEnabled {
            let m = MnsServer()
            m.expectedDevice = deviceAddress
            mns = m
            m.start { _ in
                s.pollNow()
            }
        }
    }

    func refreshInbox() {
        guard smsMonitoring, let sync, !refreshing else { return }
        refreshing = true
        sync.pollNow(resume: true)
    }

    func prepareForSleep() {
        guard !sleeping else { return }
        sleeping = true
        CodeClipboard.shared.clearIfOwned()
        if callMonitoring { calls.prepareForSleep() }
        if smsMonitoring { stop() }
    }

    func resumeAfterWake() {
        sleeping = false
        // 未收到 willSleep 的普通唤醒只提前轮询，避免在健康连接上开第二条通道。
        if smsMonitoring {
            if let sync { sync.pollNow(resume: true) }
            else { start() }
        }
        if callMonitoring { calls.resumeAfterWake() }
    }

    /// 退出只释放本次会话，不改写用户保存的监听开关。
    func shutdown() {
        CodeClipboard.shared.clearIfOwned()
        calls.stop()
        stop()
    }

    private func stop() {
        sync?.onLinkChange = nil
        sync?.onPoll = nil
        refreshing = false
        sync?.stop()
        sync = nil
        mns?.stop()
        mns = nil
        smsLink = .off
        statusNote = ""
        refresh()
    }

    // MARK: 读库

    func refresh(forceInbox: Bool = false) {
        let latest = store?.recentMessages(limit: 2) ?? []
        let count = store?.count("message") ?? 0
        if recent != latest { recent = latest }
        if forceInbox || totalCount != count { refreshInboxState() }
        if totalCount != count { totalCount = count }
    }

    private func refreshInboxState() {
        guard let store else { return }
        guard let state = store.inboxState() else { inboxError = true; return }
        if inbox != state { inbox = state }
    }

    func changeInbox(_ action: Store.InboxAction, in source: Store?) {
        guard let store, store === source else { return }
        guard store.changeInbox(action) else { inboxError = true; return }
        refreshInboxState()
    }

    // MARK: 蓝牙

    static func pairedDevices() -> [PairedDevice] {
        let list = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        return list.compactMap { d -> PairedDevice? in
            guard let a = d.addressString, !a.isEmpty else { return nil }
            let n = (d.name?.isEmpty == false) ? d.name! : a
            return PairedDevice(address: a, name: n)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// MAP MAS 的 RFCOMM 通道号从 SDP 里查；查不到退回默认值。
    static func mapChannel(for device: IOBluetoothDevice) -> BluetoothRFCOMMChannelID {
        let uuid = IOBluetoothSDPUUID(uuid16: 0x1132)
        if let rec = device.getServiceRecord(for: uuid) {
            var cid: BluetoothRFCOMMChannelID = 0
            if rec.getRFCOMMChannelID(&cid) == kIOReturnSuccess, cid != 0 { return cid }
        }
        return CHANNEL_DEFAULT
    }
}
