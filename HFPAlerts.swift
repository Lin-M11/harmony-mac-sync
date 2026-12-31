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
        case features = "AT+BRSF=0"
        case names = "AT+CIND=?"
        case values = "AT+CIND?"
        case subscribe = "AT+CMER=3,0,0,1"
    }
    enum Event: Equatable { case send(Command), ready, ring, end, failed }

    private var pending: Command? = .features
    private var answered = false
    private var failed = false
    private var buffer = [UInt8]()
    private var names: [String] = []
    private var setup: Int?
    private var active = false
    private var ringing = false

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
            case "callsetup": setup = pair[1]
            case "call": active = pair[1] != 0
            default: return []
            }
            return update()
        }
        guard let command = pending else {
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
            return [.ready] + update()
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

/// 每轮创建独立的 delegate，只关闭自己的 RFCOMM。无拨号、接听、挂断、号码或音频请求。
final class HFPAlertSession: NSObject, IOBluetoothRFCOMMChannelDelegate {
    private var channel: IOBluetoothRFCOMMChannel?
    private var parser = HFPIndicators()
    private var opened = false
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
        onEvent = nil
        let old = channel
        channel = nil
        _ = old?.setDelegate(nil)
        _ = old?.close()
    }

    private func dispatch(_ event: HFPIndicators.Event) {
        guard let channel else { return }
        if case .send(let command) = event {
            var bytes = Array((command.rawValue + "\r").utf8)
            let length = UInt16(bytes.count)
            if channel.writeSync(&bytes, length: length) != kIOReturnSuccess { onEvent?(.failed) }
        } else {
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
