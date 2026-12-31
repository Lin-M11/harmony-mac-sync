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
    precondition(feed("+CIEV: 1,0") == [.inactive] && stream.idle)
    precondition(feed("+CIEV: 7,1") == [.unsafe] && !stream.idle)
    precondition(feed("+CIEV: 7,0").isEmpty && stream.idle)
    precondition(feed("+CIEV: 2,2\r+CIEV: 2,3\r+CIEV: 2,0") == [.outgoing, .outgoing])
    precondition(feed("+CIEV: 2,1\r+CIEV: 1,1\r+CIEV: 2,0\r+CIEV: 1,0") == [.ring,.end,.active,.inactive])
    precondition(feed("+CIEV: 2,1\r+CIEV: 2,0\r+CIEV: 1,1\r+CIEV: 1,0") == [.ring,.end,.active,.inactive])
    precondition(feed("+CIEV: 2,1\r+CIEV: 1,1\r+CIEV: 1,0\r+CIEV: 2,0") == [.ring,.end,.active,.inactive])
    precondition(feed("+CIEV: 1,0").isEmpty && stream.idle)
    var busy = HFPIndicators()
    let ongoing = transcript.replacingOccurrences(of: "+CIND: 0,0,", with: "+CIND: 1,0,")
    precondition(busy.feed(Array(ongoing.utf8)) == expected + [.alreadyActive])
    precondition(busy.feed(Array("+CIEV: 1,0\r".utf8)) == [.inactive])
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
    monitor.simulateAlert(.inactive)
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
    monitor.simulateAlert(.inactive)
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
    monitor.simulateAlert(.inactive)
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
    monitor.simulateAlert(.inactive)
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

func testCallDuration() {
    let db = Store(path: ":memory:")!
    let monitor = CallMonitor()
    monitor.useStore(db)
    monitor.setKeepHistory(true)
    monitor.simulateAlert(.ready)
    func answer(_ start: TimeInterval) {
        monitor.simulateAlert(.ring)
        precondition(monitor.liveStatus == "手机正在响铃")
        monitor.ignore(revision: monitor.control.revision)
        precondition(monitor.liveStatus == "响铃中 · 提醒已忽略")
        monitor.simulateAlert(.end)
        monitor.simulateAlert(.active, uptime: start)
        precondition(monitor.isTalking && monitor.activeSince != nil && monitor.liveStatus == "通话中")
    }
    answer(1)
    precondition(db.recentCalls.count == 1 && db.recentCalls[0].talkSeconds == nil)
    let initial = db.recentCalls[0]
    precondition(initial.outcome == .answered && !initial.matches("", missedOnly: true))
    precondition(!db.state("calls_v1")!.contains("talkSeconds"))
    monitor.simulateAlert(.active, uptime: 30)
    monitor.simulateAlert(.inactive, uptime: 69.8)
    monitor.simulateAlert(.inactive, uptime: 99)
    let result = db.recentCalls[0]
    precondition(result.id == initial.id && result.talkSeconds == 68 && result.durationLabel == "1:08")
    precondition(!monitor.isTalking && monitor.liveStatus == nil && monitor.history.count == 1)
    var missed = LocalCall(phase: .incoming)
    missed.outcome = .missed
    precondition(missed.matches("未接", missedOnly: true) && !missed.matches("已接", missedOnly: true))
    var other = LocalCall(phase: .outgoing)
    other.outcome = .missed
    precondition(!other.matches("", missedOnly: true))
    print("通过：旧记录兼容、响铃到挂断的计时、重复信令去重与未接筛选")

    monitor.simulateAlert(.alreadyActive)
    precondition(monitor.isTalking && monitor.activeSince == nil)
    monitor.simulateAlert(.inactive, uptime: 101)
    precondition(monitor.history.count == 1 && monitor.history[0].talkSeconds == 68)
    answer(108)
    monitor.setKeepHistory(false)
    monitor.setKeepHistory(true)
    monitor.simulateAlert(.inactive, uptime: 120)
    precondition(db.recentCalls[0].talkSeconds == nil)
    answer(122)
    monitor.simulateAlert(.unsafe)
    monitor.simulateAlert(.inactive, uptime: 132)
    precondition(db.recentCalls[0].talkSeconds == nil)
    answer(140)
    monitor.clearHistory()
    monitor.simulateAlert(.inactive, uptime: 170)
    precondition(db.recentCalls.isEmpty)
    answer(180)
    monitor.prepareForSleep()
    precondition(!monitor.isTalking && monitor.liveStatus == nil)
    monitor.simulateAlert(.inactive, uptime: 182)
    precondition(db.recentCalls.count == 1 && db.recentCalls[0].talkSeconds == nil)
    monitor.stop()
    print("通过：中途加入不计时，多路、休眠、清空及关闭记录后不回写时长")
}

func testHistoryContacts() {
    let db = Store(path: ":memory:")!
    let monitor = CallMonitor()
    monitor.useStore(db)
    monitor.setKeepHistory(true)
    monitor.simulateAlert(.ready)
    let incoming = IncomingIdentity("+CLCC: 1,1,4,0,0,\"13800001234\",129")!
    let contact = CNMutableContact()
    contact.givenName = "示例甲"
    contact.phoneNumbers = [CNLabeledValue(label: nil, value: CNPhoneNumber(stringValue: incoming.number))]
    let match = CallerContacts.match(contact)!
    func ring() {
        monitor.simulateAlert(.ring)
        monitor.simulateIdentity(incoming)
    }
    ring()
    monitor.simulateMatch(match)
    monitor.simulateAlert(.end)
    monitor.simulateAlert(.active, uptime: 10)
    monitor.simulateAlert(.inactive, uptime: 17)
    let old = db.recentCalls[0]
    precondition(old.contactID == contact.identifier && old.talkSeconds == 7)
    precondition(monitor.historyNames[old.id] == match.name)
    precondition(old.matches("示例 1234", name: match.name))
    precondition(!db.state("calls_v1")!.contains(match.name) && !db.state("calls_v1")!.contains(incoming.number))
    monitor.setContacts(false)
    precondition(monitor.historyNames.isEmpty && !old.matches("示例"))
    contact.givenName = "改名乙"
    let renamed = CallerContacts.resolvedNames(for: db.recentCalls, contacts: [contact])
    precondition(renamed[old.id]?.contains("改名乙") == true)
    contact.phoneNumbers = []
    precondition(CallerContacts.resolvedNames(for: db.recentCalls, contacts: [contact]).isEmpty)
    print("通过：来电姓名、组合搜索与时长共存，姓名和完整号码不写入记录，关闭授权后隐藏")

    ring()
    monitor.simulateAlert(.end)
    monitor.simulateAlert(.active, uptime: 20)
    monitor.simulateAlert(.inactive, uptime: 24)
    let recent = db.recentCalls[0]
    precondition(recent.contactID == nil && recent.suffix == old.suffix)
    monitor.simulateMatch(match, record: recent.id)
    precondition(db.recentCalls[0].contactID == match.id && db.recentCalls[0].talkSeconds == 4)
    monitor.linkContact(nil, to: old.id)
    precondition(db.recentCalls[1].contactID == nil && db.recentCalls[0].contactID == match.id)
    monitor.clearHistory()
    monitor.simulateMatch(match, record: old.id)
    precondition(db.recentCalls.isEmpty && monitor.historyNames.isEmpty)
    print("通过：迟到的联系人按记录关联，同尾号不自动关联，单条解除和清空保护")
}
