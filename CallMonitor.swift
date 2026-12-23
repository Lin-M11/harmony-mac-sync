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

private struct RingBanner: View {
    let label: String
    let ignore: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "phone.fill")
                .foregroundStyle(Color.hsAccent)
                .frame(width: 40, height: 40)
                .background(Color.hsAccentSoft, in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(label).font(.hsSectionTitle).foregroundStyle(Color.hsInk)
                Text("请在手机上接听").font(.hsCaption).foregroundStyle(Color.hsInk2)
            }
            Spacer()
            PanelButton(title: "忽略", kind: .plain, fillWidth: false, action: ignore)
                .help("仅关闭这条 Mac 提醒，手机继续响铃")
        }
        .padding(16)
        .frame(width: 324, height: 82)
        .background(Color.hsSurface, in: RoundedRectangle(cornerRadius: 16))
    }
}

/// 只连接 HFP 信令。所有回调按设备实例过滤后在主队列更新。
final class CallMonitor: NSObject, IOBluetoothHandsFreeDeviceDelegate {
    enum State { case off, connecting, listening, retrying }
    var changed: ((State) -> Void)?
    private var target: IOBluetoothDevice?
    private var hf: IOBluetoothHandsFreeDevice?
    private var timer: DispatchWorkItem?
    private var expiry: DispatchWorkItem?
    private var retry = 0
    private var call = IncomingCall()
    private var panel: NSPanel?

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
        endRing()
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
            monitor.changed?(.listening)
        }
    }

    func handsFree(_ device: IOBluetoothHandsFree!, disconnected status: NSNumber!) {
        receive(device) { $0.reconnect() }
    }

    func handsFree(_ device: IOBluetoothHandsFreeDevice!, incomingCallFrom number: String!) {
        receive(device) { $0.ring(number) }
    }

    func handsFree(_ device: IOBluetoothHandsFreeDevice!, ringAttempt attempt: NSNumber!) {
        receive(device) { $0.ring() }
    }

    func handsFree(_ device: IOBluetoothHandsFreeDevice!, callSetupMode mode: NSNumber!) {
        receive(device) { monitor in
            if mode?.intValue == 1 { monitor.ring() } else { monitor.endRing() }
        }
    }

    func handsFree(_ device: IOBluetoothHandsFreeDevice!, isCallActive active: NSNumber!) {
        if active?.boolValue == true { receive(device) { $0.endRing() } }
    }

    private func ring(_ number: String? = nil) {
        let oldLabel = call.label
        call.ring(number)
        expiry?.cancel()
        let task = DispatchWorkItem { [weak self] in self?.endRing() }
        expiry = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 75, execute: task)
        guard call.visible, let screen = NSScreen.main else { return }
        if panel != nil && oldLabel == call.label { return }
        let window = panel ?? NSPanel(contentRect: NSRect(x: 0, y: 0, width: 324, height: 82),
                                     styleMask: [.borderless, .nonactivatingPanel],
                                     backing: .buffered, defer: false)
        panel = window
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.hidesOnDeactivate = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.contentView = NSHostingView(rootView: RingBanner(label: call.label) { [weak self] in
            self?.call.ignore()
            self?.panel?.orderOut(nil)
        })
        let frame = screen.visibleFrame
        window.setFrameTopLeftPoint(NSPoint(x: frame.maxX - 340, y: frame.maxY - 16))
        window.orderFrontRegardless()
    }

    private func endRing() {
        expiry?.cancel()
        expiry = nil
        call.end()
        panel?.orderOut(nil)
        panel = nil
    }
}
