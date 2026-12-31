import AppKit
import Contacts
import SwiftUI
import IOBluetooth

/// 同一通来电可先后收到 callsetup、RING、号码，多次响铃只更新同一个面板。
struct IncomingCall {
    private(set) var ringing = false
    private(set) var ignored = false
    private(set) var label = "手机来电"
    var visible: Bool { ringing && !ignored }

    mutating func ring(_ number: String? = nil) {
        ringing = true
        if let digits = number?.filter(\.isNumber), digits.count >= 7 {
            label = "尾号 " + String(digits.suffix(4))
        }
    }

    mutating func hideNumber() { label = "手机来电" }
    mutating func ignore() { if ringing { ignored = true } }
    mutating func end() { self = IncomingCall() }
}

/// HFP 事件只更新本地状态，电话指令只能由显式操作发出。
final class CallMonitor: NSObject, ObservableObject, IOBluetoothHandsFreeDeviceDelegate {
    enum State: String {
        case off = "监听已关闭"
        case connecting = "通话连接中"
        case listening = "通话已连接"
        case retrying = "等待重试"
        case paused = "通话未连接"
        case sleeping = "等待唤醒"

        var canRetry: Bool { self == .retrying || self == .paused }
    }

    struct RetryPlan {
        private var failures = 0
        private var delay = 3

        mutating func next(onlineFailure: Bool) -> Int? {
            // 手机离开蓝牙范围时保留自动重连，只限制在线时连续握手失败。
            failures = onlineFailure ? failures + 1 : 0
            guard failures < 3 else { return nil }
            defer { delay = min(60, delay * 2) }
            return delay
        }
    }

    @Published private(set) var connection: State = .off {
        didSet { changed?(connection) }
    }
    @Published private(set) var detail = "在菜单栏开启通话监听。"
    private var service = "手机通话服务"
    var changed: ((State) -> Void)?
    private var target: IOBluetoothDevice?
    private var link: PhoneLink?
    private var panel: NSPanel?
    private var incomingNumber: String?
    private var hf: IOBluetoothHandsFreeDevice?
    #if HFP_ALERTS
    private var alerts: HFPAlertSession?
    #endif
    private var timer: DispatchWorkItem?
    private var expiry: DispatchWorkItem?
    private var retry = RetryPlan()
    @Published private(set) var call = IncomingCall()
    @Published private(set) var control = CallControl()
    @Published private(set) var history: [LocalCall] = []
    @Published private(set) var keepHistory = false
    @Published private(set) var historyError = ""
    @Published private(set) var activeSince: Date?
    @Published private(set) var joinedOngoingCall = false
    private var timedRecord: (id: UUID, uptime: TimeInterval)?
    var isTalking: Bool { joinedOngoingCall || activeSince != nil }

    var liveStatus: String? {
        guard connection == .listening else { return nil }
        if call.ringing { return call.ignored ? "响铃中 · 提醒已忽略" : "手机正在响铃" }
        if isTalking { return "通话中" }
        return nil
    }
    @Published private(set) var actionCoolingDown = false
    private var current: LocalCall?
    private var outgoingSuffix: String?
    private var settling: DispatchWorkItem?
    private weak var store: Store?

    @Published private(set) var callerTicket: UUID?
    @Published private(set) var callerName: String?
    @Published private(set) var useContacts = false
    @Published private(set) var historyNames: [UUID: String] = [:]
    private var namesRevision = UUID()
    private var recordingRevision = UUID()
    @Published private(set) var contactsDenied = false
    @Published private(set) var confirming = false
    private var permissionID = UUID()
    private var confirmationStart: TimeInterval = 0

    func setContacts(_ enabled: Bool) {
        permissionID = UUID()
        let id = permissionID
        callerName = nil
        current?.contactID = nil
        historyNames = [:]
        namesRevision = UUID()
        useContacts = false
        contactsDenied = false
        guard enabled else { return }
        CNContactStore().requestAccess(for: .contacts) { [weak self] granted, _ in
            DispatchQueue.main.async {
                guard let self, self.permissionID == id else { return }
                self.useContacts = granted
                self.contactsDenied = !granted
                if granted { self.refreshNames() }
            }
        }
    }

    func refreshNames() {
        guard useContacts else { return }
        let revision = UUID()
        namesRevision = revision
        CallerContacts.resolve(history) { [weak self] names in
            guard let self, self.useContacts, self.namesRevision == revision else { return }
            var visible = names
            if let id = self.current?.id { visible[id] = self.historyNames[id] }
            self.historyNames = visible
        }
    }

    func attachSelectedContact(_ contactID: String, to id: UUID) {
        guard useContacts, let index = history.firstIndex(where: { $0.id == id }),
              history[index].contactID == nil, !contactID.isEmpty else { return }
        var updated = history
        updated[index].contactID = contactID
        saveHistory(updated)
        refreshNames()
    }

    func linkContact(_ match: CallerContacts.Match?, to id: UUID) {
        guard useContacts, let index = history.firstIndex(where: { $0.id == id }),
              history[index].suffix.count == 4 else { return }
        var updated = history
        updated[index].contactID = match?.id
        saveHistory(updated)
        if history[index].contactID == match?.id {
            namesRevision = UUID()
            historyNames[id] = match?.name
        }
    }

    private func clearIdentity() {
        callerTicket = nil
        callerName = nil
        confirming = false
    }

    func decline(_ ticket: UUID, confirmed: Bool) {
        #if HFP_ALERTS
        guard callerTicket == ticket, call.visible, connection == .listening else { return }
        if !confirmed {
            confirmationStart = ProcessInfo.processInfo.systemUptime
            confirming = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                if self?.callerTicket == ticket { self?.confirming = false }
            }
            return
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - confirmationStart
        guard confirming, elapsed >= 0.65, elapsed <= 4 else { return }
        confirming = false
        callerTicket = nil
        alerts?.confirm(ticket)
        #endif
    }

    func useStore(_ store: Store?) {
        settling?.cancel()
        settling = nil
        current = nil
        timedRecord = nil
        recordingRevision = UUID()
        namesRevision = UUID()
        historyNames = [:]
        self.store = store
        historyError = ""
        history = store?.recentCalls ?? []
        keepHistory = store?.state("keep_incoming_v15") == "1"
    }

    func setKeepHistory(_ enabled: Bool) {
        if !enabled {
            // 保存偏好失败时也先在本次会话中停止记录。
            keepHistory = false
            recordingRevision = UUID()
            timedRecord = nil
            settling?.cancel()
            settling = nil
            current = nil
        }
        guard store?.setState("keep_incoming_v15", enabled ? "1" : "0") == true else {
            historyError = "记录偏好保存失败，请在退出前重试。"
            return
        }
        keepHistory = enabled
        historyError = ""
    }

    func clearHistory() {
        guard store?.saveCalls([]) == true else {
            historyError = "清空失败，请稍后重试。"
            return
        }
        history = []
        historyNames = [:]
        namesRevision = UUID()
        recordingRevision = UUID()
        timedRecord = nil
        if settling != nil {
            settling?.cancel()
            settling = nil
            current = nil
        }
        historyError = ""
    }

    #if REGRESSION
    func simulate(_ simulated: PhoneLink, ring: Bool = false, number: String? = nil) {
        link = simulated
        refresh(ring: ring, number: number)
    }
    #endif

    func start(_ device: IOBluetoothDevice) {
        stop()
        target = device
        connect()
    }

    func stop() {
        setContacts(false)
        target = nil
        retry = RetryPlan()
        releaseSession()
        detail = "在菜单栏开启通话监听。"
        connection = .off
    }

    func retryNow() {
        guard connection.canRetry, target != nil else { return }
        timer?.cancel()
        retry = RetryPlan()
        connect()
    }

    /// 睡眠只释放本应用的通道。手动关闭和因在线握手反复失败而暂停的监听不自动恢复。
    func prepareForSleep() {
        guard connection == .listening || connection == .connecting || connection == .retrying else { return }
        connection = .sleeping
        releaseSession()
        detail = "Mac 唤醒后重新连接。"
    }

    func resumeAfterWake() {
        if connection == .sleeping {
            retry = RetryPlan()
            connect()
        } else if connection == .retrying {
            retryNow()
        }
    }

    private func releaseSession() {
        timer?.cancel()
        timer = nil
        settling?.cancel()
        settling = nil
        timedRecord = nil
        joinedOngoingCall = false
        finishRecord(interrupted: true)
        outgoingSuffix = nil
        control.update(.offline)
        endRing()
        link = nil
        #if HFP_ALERTS
        alerts?.close()
        alerts = nil
        #endif
        hf?.delegate = nil
        // 未建立通话连接时不主动断开，以免干扰同一手机上的短信同步。
        if let hf, hf.isConnected { hf.disconnect() }
        hf = nil
    }

    #if REGRESSION
    var simulatedConnect: (() -> Void)?
    #endif

    private func connect() {
        #if REGRESSION
        if let simulatedConnect { simulatedConnect(); return }
        #endif
        guard let target else { return }
        #if HFP_ALERTS
        // 实验路径不生成 PhoneLink，只有浮窗中二次确认的拒接能发送操作。
        detail = "正在连接手机的通话服务…"
        connection = .connecting
        let session = HFPAlertSession()
        alerts = session
        session.onIdentity = { [weak self, weak session] ticket, identity in
            guard let self, let session, self.alerts === session else { return }
            self.identify(ticket, identity)
        }
        session.onEvent = { [weak self, weak session] event in
            guard let self, let session, self.alerts === session else { return }
            self.handleAlert(event)
        }
        guard session.open(target) else {
            reconnect("无法打开手机通话服务。")
            return
        }
        let timeout = DispatchWorkItem { [weak self, weak session] in
            guard let self, let session, self.alerts === session, self.connection == .connecting else { return }
            self.reconnect("来电提醒握手超时。")
        }
        timer = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: timeout)
        #else
        var channel: UInt8 = 0
        if let record = target.getServiceRecord(for: IOBluetoothSDPUUID(uuid16: 0x111f)),
           record.getRFCOMMChannelID(&channel) == 0, channel > 0 {
            service = "手机通话服务（通道 \(channel)）"
        } else {
            service = "手机通话服务"
        }
        detail = "正在连接\(service)，最多等待 30 秒。"
        connection = .connecting
        guard let session = IOBluetoothHandsFreeDevice(device: target, delegate: self) else {
            reconnect("无法创建通话会话。")
            return
        }
        hf = session
        let watchdog = DispatchWorkItem { [weak self, weak session] in
            guard let self, let session, self.hf === session, self.connection == .connecting else { return }
            if session.isConnected {
                self.connected(session)
            } else {
                self.reconnect("\(self.service)连接超时。")
            }
        }
        timer = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: watchdog)
        session.connect()
        #endif
    }

    #if HFP_ALERTS
    private func identify(_ ticket: UUID, _ identity: IncomingIdentity?) {
        clearIdentity()
        guard let identity, call.visible else {
            if call.ringing { call.hideNumber() }
            return
        }
        current?.mask(identity.number)
        call.ring(identity.number)
        #if !HFP_PROBE
        callerTicket = ticket
        #endif
        if useContacts {
            let permission = permissionID
            let record = current?.id
            let revision = recordingRevision
            CallerContacts.lookup(identity.number) { [weak self] match in
                guard let self, self.useContacts, self.permissionID == permission, let match else { return }
                if self.callerTicket == ticket { self.callerName = match.name }
                guard self.recordingRevision == revision, let record else { return }
                self.applyMatch(match, record: record)
            }
        }
    }

    // 响铃很短时，查到联系人前可能已落库。按记录 ID 更新，不能用当前来电替代。
    private func applyMatch(_ match: CallerContacts.Match, record: UUID) {
        guard useContacts && keepHistory else { return }
        if current?.id == record, current?.outcome != .ambiguous {
            current?.contactID = match.id
            namesRevision = UUID()
            historyNames[record] = match.name
        } else if history.contains(where: { $0.id == record && $0.contactID == nil && $0.outcome != .ambiguous }) {
            linkContact(match, to: record)
        }
    }

    /// 只记录本次连接实际观察到的入站响铃，不据此开放旧版的接听、拨号或挂断。
    private func handleAlert(_ event: HFPIndicators.Event, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        switch event {
        case .ready:
            timer?.cancel()
            timer = nil
            retry = RetryPlan()
            detail = "已连接，来电时在 Mac 上提醒。"
            connection = .listening
        case .ring:
            guard connection == .listening, !call.ringing else { return }
            finishRecord(interrupted: false)
            if keepHistory {
                current = LocalCall(phase: .incoming)
                current?.outcome = .missed
            }
            control.invalidate()
            showRing(nil)
        case .end:
            endRing()
            // 有些手机先报告停止响铃，再报告通话激活。立即撤掉操作，短暂等待结果。
            guard let id = current?.id, settling == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.current?.id == id else { return }
                self.finishRecord(interrupted: false)
            }
            settling = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
        case .active:
            guard !isTalking else { return }
            if current?.outcome != .ambiguous {
                current?.outcome = .answered
                if let current { timedRecord = (current.id, uptime) }
            }
            finishRecord(interrupted: false)
            activeSince = Date()
        case .alreadyActive:
            // 连接时手机已经在通话，无法知道开始时间，也不凭空补一条历史。
            joinedOngoingCall = true
        case .inactive:
            activeSince = nil
            joinedOngoingCall = false
            completeDuration(at: uptime)
        case .outgoing:
            timedRecord = nil
            if !isTalking { finishRecord(interrupted: false) }
        case .declineSent:
            current?.outcome = .unconfirmed
        case .declineAccepted:
            if current?.outcome == .unconfirmed { current?.outcome = .declined }
        case .unsafe:
            if let id = current?.id { historyNames[id] = nil }
            current?.contactID = nil
            timedRecord = nil
            clearIdentity()
            call.hideNumber()
            current?.outcome = .ambiguous
        case .failed:
            reconnect("来电提醒连接已中断。")
        case .send, .response: break
        }
    }

    private func completeDuration(at now: TimeInterval) {
        defer { timedRecord = nil }
        guard keepHistory, let timed = timedRecord, now >= timed.uptime,
              let index = history.firstIndex(where: { $0.id == timed.id && $0.outcome == .answered }) else { return }
        var updated = history
        updated[index].talkSeconds = Int(now - timed.uptime)
        saveHistory(updated)
    }

    #if REGRESSION
    func simulateAlert(_ event: HFPIndicators.Event, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        handleAlert(event, uptime: uptime)
    }
    func simulateMatch(_ match: CallerContacts.Match, record: UUID? = nil) {
        useContacts = true
        if let id = record ?? current?.id { applyMatch(match, record: id) }
    }
    func simulateIdentity(_ caller: IncomingIdentity) { identify(UUID(), caller) }
    #endif
    #endif

    private func connected(_ session: IOBluetoothHandsFreeDevice) {
        timer?.cancel()
        timer = nil
        retry = RetryPlan()
        link = session
        detail = "正在读取手机通话状态。"
        connection = .listening
        refresh()
    }

    private func reconnect(_ reason: String) {
        guard let target else { return }
        let online = target.isConnected()
        let failedAttempt = connection == .connecting
        releaseSession()
        guard let delay = retry.next(onlineFailure: online && failedAttempt) else {
            detail = reason + "已暂停自动重试。可暂时断开手机上的其他免提设备，再重试。"
            connection = .paused
            return
        }
        detail = (online ? reason : "手机蓝牙未连接。") + "\(delay) 秒后自动重试。"
        connection = .retrying
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.connection == .retrying else { return }
            self.connect()
        }
        timer = task
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay), execute: task)
    }

    private func receive(_ device: IOBluetoothHandsFree?, _ action: @escaping (CallMonitor) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let device, self.hf === device else { return }
            action(self)
        }
    }

    func handsFree(_ device: IOBluetoothHandsFree!, connected status: NSNumber!) {
        receive(device) { monitor in
            guard monitor.connection == .connecting, let session = monitor.hf else { return }
            guard status?.intValue == 0 else {
                let code = status.map { String(format: "（0x%X）", $0.uint32Value) } ?? ""
                monitor.reconnect("\(monitor.service)连接失败\(code)。")
                return
            }
            // 连接标志尚未更新时保留超时复核，避免误报成功。
            if session.isConnected { monitor.connected(session) }
        }
    }

    func handsFree(_ device: IOBluetoothHandsFree!, disconnected status: NSNumber!) {
        receive(device) { $0.reconnect("通话连接已断开。") }
    }

    private func livePhase() -> CallPhase {
        link?.readPhase() ?? .offline
    }

    func handsFree(_ device: IOBluetoothHandsFreeDevice!, incomingCallFrom number: String!) {
        receive(device) { $0.refresh(ring: true, number: number) }
    }

    func handsFree(_ device: IOBluetoothHandsFreeDevice!, ringAttempt attempt: NSNumber!) {
        receive(device) { $0.refresh(ring: true) }
    }

    func handsFree(_ device: IOBluetoothHandsFreeDevice!, callSetupMode mode: NSNumber!) {
        receive(device) { $0.refresh(ring: mode?.intValue == 1) }
    }

    func handsFree(_ device: IOBluetoothHandsFreeDevice!, isCallActive active: NSNumber!) {
        receive(device) { $0.refresh() }
    }

    func handsFree(_ device: IOBluetoothHandsFreeDevice!, callHoldState held: NSNumber!) {
        receive(device) { $0.refresh() }
    }

    // 手机接听时 setup 归零与 active 置位可能分两次送达。
    // 过渡期立即撤掉按钮，短暂等待后再决定是否结束记录。
    private func refresh(ring: Bool = false, number: String? = nil) {
        let phase = livePhase()
        let wasSettling = settling != nil
        settling?.cancel()
        settling = nil
        if wasSettling && (phase == .incoming || phase == .outgoing) {
            finishRecord(interrupted: false)
        }
        if phase == .idle && current != nil && !ring {
            endRing()
            control.update(.blocked)
            let task = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.settling = nil
                self.apply(self.livePhase())
            }
            settling = task
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: task)
            return
        }
        if ring && phase == .idle {
            // 只有响铃事件时保留提醒，不开放可能误操作的控制。
            control.update(.blocked)
            showRing(number)
            return
        }
        apply(phase, number: number)
    }

    private func apply(_ phase: CallPhase, number: String? = nil) {
        if phase == .offline && connection == .listening {
            reconnect("通话连接已断开。")
            return
        }
        if phase == .incoming, let number, !number.isEmpty {
            if let prior = incomingNumber, prior != number {
                finishRecord(interrupted: true)
                endRing()
                control.invalidate()
            }
            incomingNumber = number
        }
        control.update(phase)
        if phase != .incoming { endRing() }
        if phase == .active && activeSince == nil { activeSince = Date() }
        switch phase {
        case .offline, .idle:
            finishRecord(interrupted: phase == .offline)
            if !control.pending { outgoingSuffix = nil }
        case .blocked:
            outgoingSuffix = nil
        case .incoming, .outgoing, .active:
            if current == nil {
                current = LocalCall(phase: phase, number: number)
                if phase == .outgoing { current?.setDialedSuffix(outgoingSuffix) }
            }
            outgoingSuffix = nil
            if phase == .active { current?.result = "已接通" }
            if phase == .incoming {
                current?.mask(number)
                showRing(number)
            }
        }
    }

    private func finishRecord(interrupted: Bool) {
        settling?.cancel()
        settling = nil
        activeSince = nil
        guard var record = current else { return }
        current = nil
        if interrupted { record.outcome = .interrupted }
        saveHistory(Array(([record] + history).prefix(50)))
    }

    private func saveHistory(_ updated: [LocalCall]) {
        guard store?.saveCalls(updated) == true else {
            historyError = "来电记录保存失败。"
            return
        }
        history = updated
        historyNames = historyNames.filter { id, _ in updated.contains(where: { $0.id == id }) }
        historyError = ""
    }

    /// 唯一的通话控制出口。绝不在连接、重连、响铃或超时时自动执行。
    func perform(_ action: PhoneAction, revision: UUID) {
        guard !actionCoolingDown, let link, revision == control.revision else { return }
        let live = livePhase()
        guard control.authorize(action, revision: revision, live: live) else {
            if control.phase != live { refresh() }
            return
        }
        let pending = control.revision
        if case .dial(let number) = action {
            outgoingSuffix = number.filter(\.isNumber).count >= 7 ? String(number.suffix(4)) : nil
        }
        // 接听后按钮可能原地变成挂断，防止双击操作到下一状态。
        actionCoolingDown = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.actionCoolingDown = false
        }
        link.send(action)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, self.control.revision == pending else { return }
            self.refresh()
            self.control.timeout(pending)
            self.outgoingSuffix = nil
        }
    }

    func ignore(revision: UUID) {
        guard revision == control.revision else { return }
        clearIdentity()
        #if HFP_ALERTS
        alerts?.cancelCheck()
        #endif
        call.ignore()
        panel?.orderOut(nil)
    }

    private func showRing(_ number: String?) {
        call.ring(number)
        expiry?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.endRing()
            self.finishRecord(interrupted: true)
            self.control.update(self.livePhase() == .idle ? .idle : .blocked)
        }
        expiry = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 75, execute: task)
        #if !REGRESSION
        guard call.visible, panel == nil, let screen = NSScreen.main else { return }
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 338, height: 126),
                             styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        panel = window
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.hidesOnDeactivate = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.contentView = NSHostingView(rootView: RingBanner(monitor: self))
        let frame = screen.visibleFrame
        window.setFrameTopLeftPoint(NSPoint(x: frame.maxX - 354, y: frame.maxY - 16))
        window.orderFrontRegardless()
        #endif
    }

    private func endRing() {
        expiry?.cancel()
        expiry = nil
        incomingNumber = nil
        clearIdentity()
        #if HFP_ALERTS
        alerts?.cancelCheck()
        #endif
        call.end()
        panel?.orderOut(nil)
        panel = nil
    }
}

protocol PhoneLink: AnyObject {
    func readPhase() -> CallPhase
    func send(_ action: PhoneAction)
}

extension IOBluetoothHandsFreeDevice: PhoneLink {
    func readPhase() -> CallPhase {
        guard isConnected else { return .offline }
        return CallPhase(active: indicator(IOBluetoothHandsFreeIndicatorCall),
                         setup: indicator(IOBluetoothHandsFreeIndicatorCallSetup),
                         held: indicator(IOBluetoothHandsFreeIndicatorCallHeld))
    }

    func send(_ action: PhoneAction) {
        switch action {
        case .answer: self.acceptCall()
        case .decline, .hangUp: self.endCall()
        case .dial(let number): self.dialNumber(number)
        }
    }
}
