import Foundation
import IOBluetooth
import Contacts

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
    precondition(events == expected && stream.idle)
    func feed(_ line: String) -> [Event] { stream.feed(Array((line + "\r\n").utf8)) }
    precondition(feed("+CIEV: 2,1") == [.ring] && !stream.idle)
    precondition(feed("+CIEV: 2,1\rRING\r\n+CLIP: \"123456789\"").isEmpty)
    precondition(feed("+CIEV: 2,0") == [.end] && stream.idle)
    precondition(feed("+CIEV: 1,1") == [.active] && !stream.idle)
    precondition(feed("+CIEV: 1,0").isEmpty && stream.idle)
    precondition(feed("+CIEV: 7,1") == [.unsafe] && !stream.idle)
    precondition(feed("+CIEV: 7,0").isEmpty && stream.idle)
    precondition(feed("+CIEV: 2,2\r+CIEV: 2,3\r+CIEV: 2,0") == [.outgoing, .outgoing])
    precondition(feed("+CIEV: 2,1\r+CIEV: 1,1\r+CIEV: 2,0\r+CIEV: 1,0") == [.ring,.end,.active])
    precondition(feed("+CIEV: 2,1\r+CIEV: 2,0\r+CIEV: 1,1\r+CIEV: 1,0") == [.ring,.end,.active])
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

func testIncomingHistory() {
    let incoming = IncomingIdentity("+CLCC: 1,1,4,0,0,\"13800001234\",129")!
    func contact(_ number: String) -> CNMutableContact {
        let result = CNMutableContact()
        result.phoneNumbers = [CNLabeledValue(label: nil, value: CNPhoneNumber(stringValue: number))]
        return result
    }
    let unique = contact("+86 138 0000 1234")
    let other = contact("13900001234")
    precondition(CallerContacts.uniqueMatch(incoming.number, in: [unique, other]) === unique)
    precondition(CallerContacts.uniqueMatch(incoming.number, in: [other]) == nil)
    precondition(CallerContacts.uniqueMatch(incoming.number, in: [unique, contact(incoming.number)]) == nil)
    precondition(CallerContacts.uniqueMatch("invalid", in: [contact("invalid")]) == nil)
    print("通过：虚构联系人唯一匹配、同尾号、重名号码和无效输入")

    for i in 0...3 {
        let ring = UUID()
        var check = CallCheck()
        check.sentDecline(ring: ring, now: 10)
        precondition(check.begin(now: 10.1) == nil)
        precondition(!check.completeDecline("RING", ring: ring, now: 10.2))
        let accepted = check.completeDecline(i == 1 ? "ERROR" : "OK", ring: i == 2 ? UUID() : ring, now: i == 3 ? 15 : 11)
        precondition(accepted == (i == 0))
        precondition(!check.completeDecline("OK", ring: ring, now: 11))
        precondition(check.begin(now: 16) == .query)
    }
    print("通过：仅确认同一来电的及时拒接回复，忽略过期、重复和换线回复")

    var stale = CallCheck()
    precondition(stale.begin(now: 0) == .query)
    stale.end()
    precondition(stale.begin(now: 1) == nil)
    precondition(!stale.needsNewSession(at: 4.9, idle: true))
    precondition(!stale.needsNewSession(at: 20, idle: false))
    precondition(stale.needsNewSession(at: 20, idle: true))
    precondition(stale.receive("OK", now: 21) == nil)
    precondition(!stale.needsNewSession(at: 22, idle: true))
    stale.sentDecline(ring: UUID(), now: 24)
    precondition(!stale.needsNewSession(at: 26, idle: true))
    precondition(!stale.needsNewSession(at: 30, idle: false))
    precondition(stale.needsNewSession(at: 30, idle: true))
    print("通过：未返回结果的请求保持串行，超时后只在手机空闲时恢复连接")

    let a = Store(path: ":memory:")!, b = Store(path: ":memory:")!
    let monitor = CallMonitor()
    monitor.useStore(a)
    monitor.simulateAlert(.ready)
    func ring() {
        monitor.simulateAlert(.ring)
        monitor.simulateIdentity(incoming)
        precondition(monitor.call.visible && monitor.control.phase == .offline)
    }
    ring()
    monitor.simulateAlert(.end)
    monitor.simulateAlert(.active)
    precondition(monitor.history.isEmpty && a.state("calls_v1") == nil)
    monitor.setKeepHistory(true)
    ring()
    let revision = monitor.control.revision
    monitor.ignore(revision: revision)
    monitor.simulateAlert(.end)
    ring()
    monitor.ignore(revision: revision)
    precondition(monitor.call.visible && monitor.history.first?.result == "未接")
    monitor.simulateAlert(.end)
    precondition(!monitor.call.visible)
    monitor.simulateAlert(.active)
    precondition(monitor.history.count == 2 && monitor.history.first?.result == "已接通")
    ring()
    monitor.simulateAlert(.declineSent)
    monitor.simulateAlert(.end)
    monitor.simulateAlert(.declineAccepted)
    RunLoop.main.run(until: Date().addingTimeInterval(0.7))
    let last = monitor.history[0]
    precondition(last.result == "已拒接" && last.matches("拒接 1234") && !last.matches("1234 未接"))
    precondition(!a.state("calls_v1")!.contains(incoming.number))
    ring()
    monitor.simulateAlert(.declineSent)
    monitor.simulateAlert(.end)
    ring()
    precondition(monitor.history[0].result == "拒接未确认")
    let expiredTicket = monitor.callerTicket!
    monitor.decline(expiredTicket, confirmed: false)
    monitor.decline(expiredTicket, confirmed: true)
    precondition(monitor.confirming && monitor.callerTicket == expiredTicket)
    monitor.simulateAlert(.unsafe)
    precondition(!monitor.confirming && monitor.callerTicket == nil && monitor.call.label == "手机来电")
    monitor.simulateAlert(.end)
    monitor.simulateAlert(.active)
    precondition(monitor.history[0].result == "多路或状态不明")
    print("通过：记录默认关闭、忽略、连续来电、乱序接听、拒接确认、记录搜索与完整号码不落库")

    ring()
    monitor.decline(expiredTicket, confirmed: false)
    precondition(!monitor.confirming)
    monitor.simulateAlert(.end)
    print("通过：拦截连续双击，状态变更时撤销确认、隐藏尾号并拒绝旧操作")

    var attempts = 0
    monitor.simulatedConnect = {
        attempts += 1
        monitor.simulateAlert(.ready)
    }
    ring()
    monitor.prepareForSleep()
    monitor.prepareForSleep()
    precondition(monitor.connection == .sleeping && !monitor.call.visible && monitor.callerTicket == nil)
    precondition(a.recentCalls[0].result == "监听中断")
    monitor.resumeAfterWake()
    monitor.resumeAfterWake()
    precondition(attempts == 1 && monitor.connection == .listening)
    ring()
    monitor.setKeepHistory(false)
    monitor.simulateAlert(.end)
    monitor.simulateAlert(.active)
    precondition(monitor.history.first?.result == "监听中断")
    monitor.stop()
    monitor.prepareForSleep()
    monitor.resumeAfterWake()
    precondition(attempts == 1 && monitor.connection == .off)
    monitor.simulatedConnect = nil
    monitor.useStore(b)
    precondition(!monitor.keepHistory && monitor.history.isEmpty)
    monitor.setKeepHistory(true)
    monitor.useStore(a)
    precondition(!monitor.keepHistory && !monitor.history.isEmpty)
    monitor.clearHistory()
    precondition(a.recentCalls.isEmpty)
    monitor.useStore(b)
    precondition(monitor.keepHistory && monitor.history.isEmpty)
    print("通过：休眠中断、唤醒去重、手动关闭不重连、按手机保存偏好与清空记录")
}
