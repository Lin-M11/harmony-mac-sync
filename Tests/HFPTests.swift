import Foundation
import IOBluetooth

func testHFPAlerts() {
    func descriptor(_ uuid: UInt16, _ value: Int) -> IOBluetoothSDPDataElement {
        let protocolID = IOBluetoothSDPDataElement.withType(3, sizeDescriptor: 2, size: 4,
                                                            value: IOBluetoothSDPUUID(uuid32: UInt32(uuid)))!
        let number = IOBluetoothSDPDataElement.withType(1, sizeDescriptor: 2, size: 4,
                                                       value: NSNumber(value: value))!
        return IOBluetoothSDPDataElement.withType(6, sizeDescriptor: 5, size: 10,
                                                 value: [protocolID, number] as NSArray)!
    }
    let real = descriptor(3, 3)
    precondition(HFPService.channel(in: [real]) == 3)
    precondition(HFPService.channel(in: [descriptor(0x100, 3), descriptor(3, 19)]) == 19)
    precondition(HFPService.channel(in: [descriptor(0x100, 3)]) == nil)
    precondition(HFPService.channel(in: [descriptor(3, 0)]) == nil)
    precondition(HFPService.channel(in: [descriptor(3, 31)]) == nil)
    precondition(HFPService.channel(in: [real, descriptor(3, 19)]) == nil)
    print("通过：按 SDP 协议字段选择通道，拒绝缺失、歧义和越界值")

    typealias Event = HFPIndicators.Event
    let startup = ["AT+BRSF=32","AT+CIND=?","AT+CIND?","AT+CMER=3,0,0,1"]
    precondition(HFPIndicators.Command.allCases.map(\.rawValue) == startup)
    let transcript = "+BRSF: 63\r\nOK\r\n+CIND: (\"call\",(0,1)),(\"callsetup\",(0-3)),(\"service\",(0-1)),(\"signal\",(0-5)),(\"roam\",(0,1)),(\"battchg\",(0-5)),(\"callheld\",(0-2))\r\nOK\r\n+CIND: 0,0,1,4,0,5,0\r\nOK\r\nOK\r\n"
    var stream = HFPIndicators()
    let expected: [Event] = [.send(.names), .send(.values), .send(.subscribe), .ready]
    let events = transcript.utf8.flatMap { stream.feed([$0]) }
    precondition(events == expected)
    func feed(_ line: String) -> [Event] { stream.feed(Array((line + "\r\n").utf8)) }
    precondition(feed("+CIEV: 2,1") == [.ring])
    precondition(feed("+CIEV: 2,1\rRING\r\n+CLIP: \"123456789\"").isEmpty)
    precondition(feed("+CIEV: 2,0") == [.end])
    precondition(feed("+CIEV: 2,2\r+CIEV: 2,3\r+CIEV: 2,0").isEmpty)
    precondition(feed("+CIEV: 2,1\r+CIEV: 1,1\r+CIEV: 2,0\r+CIEV: 1,0") == [.ring,.end])
    precondition(feed("+CIEV: 0,1\r+CIEV: 8,1\r+CIEV: bad,2,1").isEmpty)
    precondition(feed("+CIEV: 2,1\rNO CARRIER") == [.ring,.end])
    print("通过：按字节分包、合并回调、来电去重、挂断与手机接听收起、去电不提醒")

    var other = HFPIndicators()
    let reordered = "+BRSF: 0\rOK\r+CIND: (\"service\",(0,1)),(\"call\",(0,1)),(\"callsetup\",(0-3))\rOK\r+CIND: 1,0,1\rOK\rOK\r"
    precondition(other.feed(Array(reordered.utf8)) == expected + [.ring])
    precondition(other.feed(Array("+CIEV: 3,0\r".utf8)) == [.end])
    for invalid in ["OK\r", "ERROR\r", "+BRSF: 3\rOK\r+CIND: (\"call\",(0,1))\rOK\r", String(repeating: "x", count: 2049)] {
        var invalidSession = HFPIndicators()
        precondition(invalidSession.feed(Array(invalid.utf8)).last == .failed)
        precondition(invalidSession.feed(Array(transcript.utf8)).isEmpty)
    }
    print("通过：动态指标顺序、接入时正在响铃、无效握手与超长数据")
}

func testCallCheck() {
    let incoming = "+CLCC: 1,1,4,0,0,\"13800001234\",129"
    let other = incoming.replacingOccurrences(of: "1234", with: "5678")
    let caller = IncomingIdentity(incoming)!
    precondition(caller.suffix == "1234")
    precondition(CallerContacts.key("+86 138-0000-1234") == caller.number)
    precondition(CallerContacts.key("1234") == nil)
    for scenario in 0...6 {
        var gate = CallCheck()
        precondition(gate.begin(now: 0) == .query)
        precondition(gate.receive(incoming, now: 0.1) == nil)
        precondition(gate.receive("OK", now: 0.2) == .identified(caller))
        let id = gate.ticket
        precondition(gate.confirm(UUID(), now: 1) == nil)
        precondition(gate.confirm(id, now: 1) == .query)
        precondition(gate.confirm(id, now: 1) == nil)
        if scenario == 1 { gate.end() }
        if scenario == 2 { _ = gate.receive(other, now: 1.1) }
        var row = scenario == 3 ? other : incoming
        if scenario == 4 { row = row.replacingOccurrences(of: ",4,", with: ",0,") }
        _ = gate.receive(row, now: 1.2)
        let action = gate.receive(scenario == 5 ? "ERROR" : "OK", now: scenario == 6 ? 4 : 1.3)
        precondition((action == .decline) == (scenario == 0))
        precondition(gate.receive("OK", now: 1.4) == nil)
    }
    print("通过：号码、重复确认、失效、换人、多路、已接通、拒绝与超时")
}
