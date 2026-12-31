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

func testInbox() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("inbox.db").path
    let sender = "100'00"
    let old = Sms(handle: "old", body: "old", peerNumber: sender)
    do {
        let legacy = Store(path: path)!
        precondition(legacy.saveMessage(old))
        precondition(legacy.exec("DROP TABLE local_unread; DROP TABLE pinned_sender"))
    }
    let db = Store(path: path)!
    let other = Store(path: ":memory:")!
    precondition(db.inboxState() == InboxState() && db.count("message") == 1)
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyyMMdd'T'HHmmss"
    let now = Date()
    func sample(_ id: String, _ offset: TimeInterval, _ number: String) -> Sms {
        Sms(handle: id, body: "验证码 " + id, datetime: formatter.string(from: now.addingTimeInterval(offset)),
            peerNumber: number, peerName: "同名")
    }
    let early = sample("1234", -305, sender)
    let fresh = sample("2345", -120, sender)
    let newer = sample("3456", -20, "10000")
    let future = sample("4567", 120, "10000")
    let unknown = Sms(handle: "unknown", body: "验证码 0123")
    precondition(db.insertFresh([early, fresh, fresh])?.count == 2)
    let pending = db.inboxState()!.unread
    precondition(pending.count == 2)
    precondition(db.changeInbox(.pin(sender, true)))
    precondition(db.changeInbox(.pin(sender, true)))
    precondition(!db.changeInbox(.pin("  ", true)))
    precondition(db.inboxState()?.pins == [.init(number: sender, name: "同名")])
    precondition(db.insertFresh([newer, future, unknown])?.count == 3)
    precondition(db.changeInbox(.readThrough(pending.max()!)))
    let ids = db.inboxState()!.unread
    precondition(ids.count == 3 && ids.isDisjoint(with: pending))
    precondition(db.changeInbox(.unread(pending.max()!, true)))
    precondition(db.changeInbox(.unread(ids.min()!, false)))
    precondition(db.insertFresh([fresh, newer])?.isEmpty == true)
    let restored = Store(path: path)!.inboxState()!
    precondition(restored == db.inboxState() && restored.unread.count == 3)
    precondition(restored.pinned(sender) && other.inboxState() == InboxState())
    print("通过：升级保留、置顶去重、单条读写、批量操作不覆盖后到短信、重启与设备隔离")

    let history = MessageHistory()
    let source = MessageHistory.Source(path: path, count: db.count("message"))
    let all = try await history.search(source, filter: .init(keyword: "", since: nil, codesOnly: false))
    let filtered = try await history.search(source, filter: .init(keyword: "同名", since: nil, codesOnly: true,
                                                                  sender: sender, unread: restored.unread))
    precondition(filtered.flatMap(\.messages).map(\.handle) == [fresh.handle])
    precondition(MessageHistory.latestCode(in: all, at: now) == "3456")
    precondition(MessageHistory.latestCode(in: filtered, at: now) == "2345")
    precondition(MessageHistory.latestCode(in: filtered, at: now.addingTimeInterval(181)) == nil)
    precondition(db.changeInbox(.pin(sender, false)))
    precondition(db.inboxState()?.pins.isEmpty == true)
    precondition(db.exec("CREATE TRIGGER deny_unread BEFORE INSERT ON local_unread BEGIN SELECT RAISE(ABORT,'test'); END;"))
    precondition(db.insertFresh([Sms(handle: "retry")]) == nil && !db.isSeen("retry"))
    precondition(db.count("message") == source.count && db.inboxState()?.unread == restored.unread)
    print("通过：置顶与未读组合筛选、同名隔离、快捷复制时限、未知时间及未读写入失败回滚")
}

func testAppRecovery() {
    let wasEnabled = mnsEnabled
    mnsEnabled = false
    defer { mnsEnabled = wasEnabled }
    let db = Store(path: ":memory:")!, stale = Store(path: ":memory:")!
    let fake = OfflineDevice()
    let model = AppModel(sample: db, device: fake, alerts: true)
    let monitor = model.calls
    monitor.setKeepHistory(true)
    monitor.simulateAlert(.ready)
    monitor.simulateAlert(.ring)
    let sms = Sms(handle: "test", body: "测试", peerNumber: "12345")
    precondition(db.insertFresh([sms])?.count == 1)
    model.refresh()
    precondition(model.inbox.unread.count == 1 && model.totalCount == 1)
    model.changeInbox(.readThrough(1), in: stale)
    precondition(model.inbox.unread.count == 1)
    model.changeInbox(.pin(sms.peerNumber, true), in: db)
    precondition(model.inbox.pinned(sms.peerNumber) && monitor.call.visible)
    var reconnects = 0
    monitor.simulatedConnect = { [weak monitor] in
        reconnects += 1
        monitor?.simulateAlert(.ready)
    }
    model.prepareForSleep()
    model.prepareForSleep()
    precondition(model.smsMonitoring && model.callMonitoring && model.smsLink == .off)
    precondition(model.callState == .sleeping && !monitor.call.visible)
    model.resumeAfterWake()
    model.resumeAfterWake()
    RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    precondition(reconnects == 1 && fake.attempts == 1 && model.callState == .listening)
    precondition(model.stateLabel == "仅通话" && monitor.history.first?.result == "监听中断")
    model.shutdown()
    precondition(db.insertFresh([sms])?.isEmpty == true && db.inboxState() == model.inbox)
    print("通过：模拟短信与来电共存、拦截旧窗口写入、休眠保留开关、唤醒仅建一条连接")
    precondition(db.resetDeviceData() && db.inboxState() == InboxState() && db.recentCalls.isEmpty)
    precondition(db.insertFresh([sms])?.count == 1 && db.inboxState()?.unread.count == 1)
    print("通过：临时数据库重置后置顶、未读和通话记录同时清理，行号复用不影响新短信")
}
