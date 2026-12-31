import Foundation
import IOBluetooth

/// 只解析已配对手机的 HFP 网关，不能把协议 UUID、本机端口或其他服务当成远端通道。
enum HFPService {
    static func channel(in descriptors: [IOBluetoothSDPDataElement]) -> UInt8? {
        var channel: UInt8?
        for item in descriptors {
            guard let fields = item.getArrayValue() as? [IOBluetoothSDPDataElement],
                  let uuid = fields.first?.getUUIDValue(),
                  uuid.isEqual(to: IOBluetoothSDPUUID(uuid16: 0x0003)) else { continue }
            guard channel == nil, fields.count == 2, fields[1].getTypeDescriptor() == 1,
                  let value = fields[1].getNumberValue()?.intValue, (1...30).contains(value) else { return nil }
            channel = UInt8(value)
        }
        return channel
    }

    static func channel(for device: IOBluetoothDevice) -> UInt8? {
        guard device.isPaired(),
              let record = device.getServiceRecord(for: IOBluetoothSDPUUID(uuid16: 0x111f)),
              let classes = record.getAttributeDataElement(1),
              classes.containsValue(IOBluetoothSDPUUID(uuid16: 0x111f)),
              let entries = record.getAttributeDataElement(4)?.getArrayValue() as? [IOBluetoothSDPDataElement] else { return nil }
        return channel(in: entries)
    }
}

/// 只协商基本通话指示器。手机决定指示器顺序，不能写死 callsetup 的索引。
struct HFPIndicators {
    enum Command: String, CaseIterable {
        case features = "AT+BRSF=32"
        case names = "AT+CIND=?"
        case values = "AT+CIND?"
        case subscribe = "AT+CMER=3,0,0,1"
    }
    enum Event: Equatable {
        case send(Command), ready, ring, end, failed, response(String), unsafe
        case active, alreadyActive, inactive, outgoing, declineSent, declineAccepted
    }

    private var pending: Command? = .features
    private var answered = false
    private var failed = false
    private var buffer = [UInt8]()
    private var names: [String] = []
    private var setup: Int?
    private var active = false
    private var held = false
    private var ringing = false
    var idle: Bool { pending == nil && setup == 0 && !active && !held && !failed }
    var safeToCheck: Bool { ringing && !active && !held && names.contains("callheld") && !failed }

    mutating func feed(_ data: [UInt8]) -> [Event] {
        var events = [Event]()
        for byte in data {
            guard !failed else { break }
            if byte == 13 || byte == 10 {
                guard !buffer.isEmpty else { continue }
                let line = String(decoding: buffer, as: UTF8.self).trimmingCharacters(in: .whitespaces)
                buffer.removeAll(keepingCapacity: true)
                events += consume(line)
            } else if buffer.count < 2048 {
                buffer.append(byte)
            } else {
                failed = true
                events.append(.failed)
            }
        }
        return events
    }

    private mutating func update() -> [Event] {
        guard pending == nil else { return [] }
        let next = setup == 1 && !active
        guard next != ringing else { return [] }
        ringing = next
        return [next ? .ring : .end]
    }

    private mutating func consume(_ line: String) -> [Event] {
        if line.hasPrefix("+CIEV:") {
            guard let pair = numbers(line), pair.count == 2, pair[0] > 0, pair[0] <= names.count else { return [] }
            switch names[pair[0] - 1] {
            case "callsetup":
                guard pair[1] <= 3 else { return [.unsafe] }
                setup = pair[1]
                if pending == nil && pair[1] >= 2 { return update() + [.outgoing] }
            case "call":
                guard pair[1] <= 1 else { return [.unsafe] }
                let previouslyActive = active
                active = pair[1] == 1
                if pending == nil && active != previouslyActive {
                    // 接通后若手机还未清除上一通的 callsetup，不让挂断触发第二次响铃。
                    if active && ringing { setup = 0 }
                    return active ? update() + [.active] : [.inactive] + update()
                }
            case "callheld":
                held = pair[1] != 0
                if held { return [.unsafe] }
            default: return []
            }
            return update()
        }
        guard let command = pending else {
            if line.hasPrefix("+CCWA:") { return [.unsafe] }
            if line.hasPrefix("+CLCC:") || line == "OK" || line == "ERROR" || line.hasPrefix("+CME ERROR") {
                return [.response(line)]
            }
            if line == "NO CARRIER" { setup = 0; return update() }
            return []
        }
        if line == "ERROR" || line.hasPrefix("+CME ERROR") {
            failed = true
            return [.failed]
        }
        if line == "OK" {
            guard answered || command == .subscribe else { failed = true; return [.failed] }
            answered = false
            switch command {
            case .features: pending = .names
            case .names: pending = .values
            case .values: pending = .subscribe
            case .subscribe: pending = nil
            }
            if let pending { return [.send(pending)] }
            return [.ready] + (active ? [.alreadyActive] : update())
        }
        switch command {
        case .features where line.hasPrefix("+BRSF:"):
            answered = numbers(line)?.count == 1
        case .names where line.hasPrefix("+CIND:"):
            let fields = line.components(separatedBy: "\"")
            names = fields.enumerated().compactMap { $0.offset % 2 == 1 ? $0.element.lowercased() : nil }
            answered = fields.count % 2 == 1 && names.contains("callsetup") && names.contains("call")
                && names.count == Set(names).count
        case .values where line.hasPrefix("+CIND:"):
            guard let values = numbers(line), values.count == names.count,
                  let i = names.firstIndex(of: "callsetup"), let j = names.firstIndex(of: "call"),
                  (0...3).contains(values[i]), (0...1).contains(values[j]) else { return [] }
            setup = values[i]
            active = values[j] == 1
            held = names.firstIndex(of: "callheld").map { values[$0] != 0 } ?? true
            answered = true
        default: break
        }
        return []
    }

    private func numbers(_ line: String) -> [Int]? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        var result = [Int]()
        for value in line[line.index(after: colon)...].split(separator: ",", omittingEmptySubsequences: false) {
            guard let n = Int(value.trimmingCharacters(in: .whitespaces)), n >= 0 else { return nil }
            result.append(n)
        }
        return result
    }
}

/// 每轮创建独立的 delegate。只在显式确认并复核同一来电后才允许拒接。
final class HFPAlertSession: NSObject, IOBluetoothRFCOMMChannelDelegate {
    private var channel: IOBluetoothRFCOMMChannel?
    private var parser = HFPIndicators()
    private var opened = false
    private var check = CallCheck()
    private var ringID = UUID()
    private var watchdog: DispatchWorkItem?
    var onIdentity: ((UUID, IncomingIdentity?) -> Void)?
    var onEvent: ((HFPIndicators.Event) -> Void)?

    func open(_ device: IOBluetoothDevice) -> Bool {
        guard channel == nil, let id = HFPService.channel(for: device) else { return false }
        var candidate: IOBluetoothRFCOMMChannel?
        let result = device.openRFCOMMChannelAsync(&candidate, withChannelID: id, delegate: self)
        guard result == kIOReturnSuccess, let candidate else { return false }
        channel = candidate
        return true
    }

    func close() {
        watchdog?.cancel()
        watchdog = nil
        onEvent = nil
        onIdentity = nil
        check.end()
        let old = channel
        channel = nil
        _ = old?.setDelegate(nil)
        _ = old?.close()
    }

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func cancelCheck() { check.end() }

    func confirm(_ id: UUID) {
        guard parser.safeToCheck, channel?.isOpen() == true else { return }
        perform(check.confirm(id, now: now))
    }

    private func write(_ text: String) {
        guard let channel, channel.isOpen() else { onEvent?(.failed); return }
        var bytes = Array((text + "\r").utf8)
        let length = UInt16(bytes.count)
        if channel.writeSync(&bytes, length: length) != kIOReturnSuccess { onEvent?(.failed) }
    }

    // 未收到终结符的指令不能直接丢弃，否则迟到的 OK 可能被下一次查询误用。
    // 只在手机已空闲时重建信令连接。绝不补发拒接，也不在响铃和通话期间断开。
    private func watchReply(after delay: TimeInterval = 5) {
        watchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.channel != nil, self.check.waitingForReply else { return }
            if self.check.needsNewSession(at: self.now, idle: self.parser.idle) {
                self.onEvent?(.failed)
            } else {
                self.watchReply(after: 2)
            }
        }
        watchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func perform(_ action: CallCheck.Action?) {
        switch action {
        case .query:
            watchReply()
            write("AT+CLCC")
        case .identified(let caller): onIdentity?(check.ticket, caller)
        case .blocked: onIdentity?(check.ticket, nil)
        case .decline:
            // 等本批及已排队的状态变化处理完。发生任何换线、关闭或超时均放弃。
            let ticket = check.ticket
            let limit = now + 0.2
            DispatchQueue.main.async { [weak self] in
                guard let self, self.check.ticket == ticket, self.parser.safeToCheck,
                      self.now <= limit, self.channel?.isOpen() == true else { return }
                #if !HFP_PROBE
                self.check.sentDecline(ring: self.ringID, now: self.now)
                self.watchReply()
                self.onEvent?(.declineSent)
                self.write("AT+CHUP")
                #endif
            }
        case nil: break
        }
    }

    private func dispatch(_ event: HFPIndicators.Event) {
        guard channel != nil else { return }
        switch event {
        case .send(let command): write(command.rawValue)
        case .ring:
            ringID = UUID()
            onEvent?(event)
            if parser.safeToCheck { perform(check.begin(now: now)) }
        case .response(let line):
            if check.completeDecline(line, ring: ringID, now: now) { onEvent?(.declineAccepted) }
            perform(check.receive(line, now: now))
            if !check.waitingForReply { watchdog?.cancel(); watchdog = nil }
        case .unsafe, .end, .failed:
            check.end()
            if event == .end && check.waitingForReply { watchReply(after: 1) }
            onIdentity?(check.ticket, nil)
            onEvent?(event)
        case .ready, .active, .alreadyActive, .inactive, .outgoing, .declineSent, .declineAccepted:
            onEvent?(event)
        }
    }

    func rfcommChannelOpenComplete(_ ch: IOBluetoothRFCOMMChannel!, status: IOReturn) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let ch, self.channel === ch, !self.opened else { return }
            guard status == kIOReturnSuccess, ch.isOpen() else { self.onEvent?(.failed); return }
            self.opened = true
            self.dispatch(.send(.features))
        }
    }

    func rfcommChannelData(_ ch: IOBluetoothRFCOMMChannel!, data pointer: UnsafeMutableRawPointer!, length: Int) {
        guard let pointer, length > 0 else { return }
        let bytes = Array(UnsafeRawBufferPointer(start: pointer, count: length))
        DispatchQueue.main.async { [weak self] in
            guard let self, let ch, self.channel === ch, self.opened else { return }
            for event in self.parser.feed(bytes) { self.dispatch(event) }
        }
    }

    func rfcommChannelClosed(_ ch: IOBluetoothRFCOMMChannel!) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let ch, self.channel === ch else { return }
            self.onEvent?(.failed)
        }
    }
}
