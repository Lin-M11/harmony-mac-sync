import AppKit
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

    mutating func ignore() { if ringing { ignored = true } }
    mutating func end() { self = IncomingCall() }
}

/// HFP 事件只更新本地状态，电话指令只能由显式操作发出。
final class CallMonitor: NSObject, ObservableObject, IOBluetoothHandsFreeDeviceDelegate {
    enum State { case off, connecting, listening, retrying }
    var changed: ((State) -> Void)?
    private var target: IOBluetoothDevice?
    private var link: PhoneLink?
    private var panel: NSPanel?
    private var incomingNumber: String?
    private var hf: IOBluetoothHandsFreeDevice?
    private var timer: DispatchWorkItem?
    private var expiry: DispatchWorkItem?
    private var retry = 0
    @Published private(set) var call = IncomingCall()
    @Published private(set) var control = CallControl()
    @Published private(set) var history: [LocalCall] = []
    @Published private(set) var activeSince: Date?
    @Published private(set) var actionCoolingDown = false
    private var current: LocalCall?
    private var outgoingSuffix: String?
    private var settling: DispatchWorkItem?
    private weak var store: Store?

    func useStore(_ store: Store?) {
        self.store = store
        history = store?.recentCalls ?? []
    }

    func clearHistory() {
        store?.recentCalls = []
        history = store?.recentCalls ?? []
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
        target = nil
        retry = 0
        releaseSession()
        changed?(.off)
    }

    private func releaseSession() {
        timer?.cancel()
        timer = nil
        settling?.cancel()
        settling = nil
        finishRecord(interrupted: true)
        outgoingSuffix = nil
        control.update(.offline)
        endRing()
        link = nil
        hf?.delegate = nil
        hf?.disconnect()
        hf = nil
    }

    private func connect() {
        guard let target else { return }
        changed?(.connecting)
        guard let session = IOBluetoothHandsFreeDevice(device: target, delegate: self) else {
            reconnect()
            return
        }
        hf = session
        let watchdog = DispatchWorkItem { [weak self] in self?.reconnect() }
        timer = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: watchdog)
        session.connect()
    }

    private func reconnect() {
        releaseSession()
        guard target != nil else { return }
        changed?(.retrying)
        let delay = [3, 6, 12, 30, 60][min(4, retry)]
        retry += 1
        let task = DispatchWorkItem { [weak self] in self?.connect() }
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
            guard status?.intValue == 0 else { monitor.reconnect(); return }
            monitor.timer?.cancel()
            monitor.timer = nil
            monitor.retry = 0
            monitor.link = monitor.hf
            monitor.changed?(.listening)
            monitor.refresh()
        }
    }

    func handsFree(_ device: IOBluetoothHandsFree!, disconnected status: NSNumber!) {
        receive(device) { $0.reconnect() }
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
        activeSince = nil
        guard var record = current else { return }
        current = nil
        if interrupted { record.result = "监听中断" }
        history = Array(([record] + history).prefix(50))
        store?.recentCalls = history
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
