import Foundation
import SQLite3

@main
struct Regression {
    @MainActor
    static func main() async throws {
        testHFPAlerts()
        testCallCheck()
        testIncomingHistory()
        testCallDuration()
        testHistoryContacts()
        try baseline()
        try testSMSFeatures()
        testAppRecovery()
        try await testSearch()
        try await testInbox()
    }

    static func baseline() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = "AA-BB-CC-DD-EE-01", b = "aa:bb:cc:dd:ee:02"
        let legacy = root.appendingPathComponent("messages.db")
        let first = Sms(handle: "1", subject: "old")
        let second = Sms(handle: "2", body: "secret-123456", peerNumber: "13811112222")
        do {
            let original = Store(path: legacy.path)!
            precondition(original.bootstrap([first]))
            precondition(original.insertFresh([second])?.count == 1)
        }
        let backup = try Data(contentsOf: legacy)
        let phone = Store.open(address: a, previous: a, root: root.path)!
        let other = Store.open(address: b, previous: b, root: root.path)!
        precondition(phone.isSeen("1") && phone.recentMessages(limit: 1).first?.body == second.body)
        precondition(other.count("message") == 0 && other.state("bootstrap_at") == nil)
        precondition(other.bootstrap([]) && other.state("bootstrap_at") != nil)
        precondition(deviceKey("../anything") == nil)
        precondition(isEmptyListing("<MAP-msg-listing version=\"1.0\">\n</MAP-msg-listing>"))
        precondition(isEmptyListing("<MAP-msg-listing/>"))
        precondition(!isEmptyListing("<MAP-msg-listing><msg bad"))
        precondition(!isEmptyListing("not an XML listing"))
        let preserved = try Data(contentsOf: legacy)
        precondition(backup == preserved)
        print("通过：旧库保留、设备隔离、空基线、异常列表")

        precondition(listingParameters(limit: 20, offset: 0) == [1,2,0,20])
        precondition(listingParameters(limit: 20, offset: 258) == [1,2,0,20,2,2,1,2])
        var scan = InboxScan()
        let offline = (3...52).reversed().map { Sms(handle: String($0)) }
        precondition(scan.append(Array(offline.prefix(20)), limit: 20, store: phone) == .more)
        precondition(scan.offset == 20)
        precondition(scan.append(Array(offline[19..<39]), limit: 20, store: phone) == .more)
        precondition(scan.append(Array(offline[39...]) + [second], limit: 20, store: phone) == .complete)
        precondition(scan.messages.count == 50)
        var repeated = InboxScan()
        precondition(repeated.append([second], limit: 1, store: other) == .more)
        precondition(repeated.append([second], limit: 1, store: other) == .incomplete)
        var wider = InboxScan()
        let wide = [Sms(handle: "8"), second, Sms(handle: "pre-baseline")]
        precondition(wider.append(wide, limit: 200, store: phone) == .complete)
        precondition(wider.messages.map(\.handle) == ["8"])
        var posts = 0
        phone.deliver(scan.messages) { _, _, _, complete in posts += 1; complete(true) }
        precondition(posts == 1 && phone.count("message") == 51)
        let restart = Store.open(address: a, previous: b, root: root.path)!
        restart.deliver(offline) { _, _, _, _ in fatalError("重启后重复提交") }
        precondition(restart.recentMessages(limit: 50).allSatisfy(\.notified))
        print("通过：50 条跨页补拉、重叠页、重复页、合并通知和重启去重")

        other.deliver([second]) { _, _, body, complete in
            precondition(body == second.body)
            complete(false)
        }
        precondition(other.recentMessages(limit: 1).first?.notified == false)
        precondition(!logBuffer.contains(second.body) && !logBuffer.contains(second.peerNumber))
        precondition(other.exec("CREATE TRIGGER deny BEFORE INSERT ON message WHEN NEW.handle='4' BEGIN SELECT RAISE(ABORT,'test'); END;"))
        precondition(other.insertFresh([Sms(handle:"3"), Sms(handle:"4")]) == nil)
        precondition(!other.isSeen("3") && other.count("message") == 1)
        print("通过：拒绝通知、日志脱敏、批量事务失败回滚")

        let noOwner = root.appendingPathComponent("unknown")
        try FileManager.default.createDirectory(at: noOwner, withIntermediateDirectories: true)
        try backup.write(to: noOwner.appendingPathComponent("messages.db"))
        let unbound = Store.open(address: b, previous: "", root: noOwner.path)!
        let reselected = Store.open(address: a, previous: a, root: noOwner.path)!
        precondition(unbound.count("message") == 0 && reselected.count("message") == 0)
        print("通过：旧库归属未知时不分给新设备、宽窗口停止于已见边界")

        testPhoneControls(phone, other)
        let monitor = CallMonitor()
        for event in ["connected", "disconnected", "ringAttempt", "incomingCallFrom", "callSetupMode", "isCallActive", "callHoldState"] {
            precondition(monitor.responds(to: NSSelectorFromString("handsFree:\(event):")))
        }
        var call = IncomingCall()
        call.ring()
        precondition(call.visible)
        call.ring("13812345678")
        precondition(call.label == "尾号 5678")
        call.ignore()
        call.ring()
        precondition(!call.visible && call.ringing)
        call.end()
        precondition(!call.visible && !call.ringing)
        call.ring()
        precondition(call.visible && call.label == "手机来电")
        print("通过：重复响铃、号码脱敏、忽略、本次结束和下一通来电")
    }
}
