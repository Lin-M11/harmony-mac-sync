import AppKit
import IOBluetooth

private final class OfflineDevice: MAPDevice {
    var attempts = 0
    func isConnected() -> Bool { false }
    func connectBase(_ delegate: Sync) -> IOReturn {
        attempts += 1
        return kIOReturnNotReady
    }
    func openMAP(_ channel: inout IOBluetoothRFCOMMChannel?, id: UInt8, delegate: Sync) -> IOReturn {
        fatalError("离线时不应打开通道")
    }
}

func testSMSFeatures() throws {
    let positives = [
        "【示例】尾号1234，验证码为 003762，5 分钟内有效": "003762",
        "验证码：【０１２３】": "0123",
        "您的动态密码是 12345678。": "12345678",
        "123456 是您的登录验证码。": "123456",
        "Your OTP is 123-456.": "123456",
        "765432 is your Example verification code.": "765432",
        "SECURITY CODE: 654 321": "654321",
        "校验码 13579": "13579",
        "验证码 0123，验证码 0123": "0123"
    ]
    for (sample, code) in positives { precondition(firstVerificationCode(in: sample) == code, sample) }
    for negative in [
        "验证码仅用于本人登录，客服电话 95555", "尾号 1234 消费 5678 元", "验证码 1000元",
        "验证码 2026-02-01", "验证码: 13812345678", "验证码 1234 5678", "验证码 123", "验证码 123456789",
        "验证码 1234，校验码 5678", "验证码 X123456", "验证码1234abc", "ZIP code 12345",
        "Promo code 1324", "barcode 123456", "取件码 123456", "验证码失效，订单号 20261101"
    ] { precondition(firstVerificationCode(in: negative) == nil, negative) }
    print("通过：中英文、前置码、全角、前导零、分组数字及误识别保护")

    let db = Store(path: ":memory:")!
    let body = "验证码 003762"
    let sms = Sms(handle: "a", subject: body, peerNumber: "12345", peerName: "示例")
    var titles = [String]()
    for (index, preview) in SMSPreview.allCases.enumerated() {
        var message = sms
        message.handle = String(index)
        let ok = db.deliver([message], preview: preview) { title, subtitle, text, complete in
            titles.append(title)
            switch preview {
            case .hidden: precondition(title == "短信同步" && subtitle.isEmpty && text == "收到一条新短信")
            case .codes: precondition(title == "示例" && !text.contains("003762"))
            case .full: precondition(text == body && subtitle == sms.peerNumber)
            }
            complete(true)
        }
        precondition(ok && db.recentMessages(limit: 1).first?.body == body)
    }
    precondition(titles.count == 3 && !logBuffer.contains(body))
    precondition(SMSPreview.codes.content(sender: "示例", body: "普通短信").body == "普通短信")
    for sample in ["验证码 A12BCD", "验证码 1111，验证码 2222"] {
        precondition(firstVerificationCode(in: sample) == nil)
        precondition(SMSPreview.codes.content(sender: "示例", body: sample).body != sample)
    }
    print("通过：三种通知预览、摘要回退和原文保留")

    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let clipboard = CodeClipboard(board: board)
    precondition(clipboard.copy("003762", lifetime: 0.05))
    precondition(board.string(forType: .string) == "003762")
    RunLoop.main.run(until: Date().addingTimeInterval(0.12))
    precondition(board.string(forType: .string) == nil)
    precondition(clipboard.copy("1111", lifetime: 0.05))
    precondition(clipboard.copy("2222"))
    RunLoop.main.run(until: Date().addingTimeInterval(0.12))
    precondition(board.string(forType: .string) == "2222")
    board.clearContents()
    board.setString("2222", forType: .string)
    clipboard.clearIfOwned()
    precondition(board.string(forType: .string) == "2222")
    precondition(!clipboard.copy("bad"))
    precondition(clipboard.copy("8675"))
    clipboard.clearIfOwned()
    precondition(board.string(forType: .string) == nil)
    print("通过：隔离剪贴板超时清理、连续复制、同内容外部写入、退出清理")

    let device = OfflineDevice()
    let sync = Sync(store: db, device: device, channelID: 26, once: false)
    var results: [Sync.PollResult] = []
    sync.onPoll = { results.append($0) }
    sync.phase = .listing
    sync.acc = Array("invalid".utf8)
    sync.finishListing()
    sync.acc = Array("<MAP-msg-listing/>".utf8)
    sync.finishListing()
    precondition(db.exec("CREATE TRIGGER deny BEFORE INSERT ON message BEGIN SELECT RAISE(ABORT,'test'); END;"))
    sync.bodyQueue = [sms]
    sync.deliverFresh()
    precondition(results == [.invalidListing, .success, .writeFailed] && !db.isSeen(sms.handle))
    sync.scheduleReconnect()
    sync.pollNow()
    precondition(sync.phase == .idle)
    sync.pollNow(resume: true)
    sync.connectionComplete(nil, status: kIOReturnSuccess)
    sync.pollNow(resume: true)
    RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    precondition(device.attempts == 1 && sync.phase == .idle)
    sync.stop()
    sync.pollNow(resume: true)
    RunLoop.main.run(until: Date().addingTimeInterval(2.1))
    precondition(device.attempts == 1)
    print("通过：异常列表和写入失败不报成功、唤醒提前重试、过期回调、重复请求与停止保护")
}

func testSearch() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let db = Store(path: root.appendingPathComponent("one.db").path)!
    let other = Store(path: root.appendingPathComponent("two.db").path)!
    let code = Sms(handle: "1", body: "Example 验证码 012345", datetime: "20260101T103000",
                   peerNumber: "+86 123-4567", peerName: "书店")
    let percent = Sms(handle: "2", body: "折扣 10% 有效", datetime: "20260102T103000", peerName: "书店")
    let underscore = Sms(handle: "3", body: "订阅_A", datetime: "20251201T103000")
    precondition(db.insertFresh([code, percent, underscore])?.count == 3)
    let history = MessageHistory()
    func check(_ query: String, _ ids: [String], since: Date? = nil, codes: Bool = false, store: Store) async throws {
        let source = MessageHistory.Source(path: store.path, count: store.count("message"))
        let filter = MessageFilter(keyword: query, since: since, codesOnly: codes)
        let days = try await history.search(source, filter: filter)
        precondition(days.flatMap(\.messages).map(\.handle) == ids)
    }
    try await check("", ["2","1","3"], store: db)
    try await check("%", ["2"], store: db)
    try await check("_", ["3"], store: db)
    try await check(" 书店    EXAMPLE 1234567 ", ["1"], codes: true, store: db)
    try await check("书店", ["2"], since: parseStamp("20260102T000000"), store: db)
    try await check("", ["1"], codes: true, store: db)
    try await check("不存在", [], store: db)
    precondition(db.insertFresh([Sms(handle: "4", body: "更新")])?.count == 1)
    try await check("更新", ["4"], store: db)
    try await check("", [], store: other)
    print("通过：多词搜索、字面符号、跨字段、时间排序、验证码筛选、刷新与设备隔离")
}
