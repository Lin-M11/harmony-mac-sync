import Foundation

private final class MockPhone: PhoneLink {
    var phase = CallPhase.idle
    var sent: [PhoneAction] = []
    func readPhase() -> CallPhase { phase }
    func send(_ action: PhoneAction) { sent.append(action) }
}

func testPhoneControls(_ first: Store, _ second: Store) {
    var plan = CallMonitor.RetryPlan()
    precondition(plan.next(onlineFailure: true) == 3)
    precondition(plan.next(onlineFailure: true) == 6)
    precondition(plan.next(onlineFailure: true) == nil)
    for _ in 0..<10 { precondition(plan.next(onlineFailure: false) != nil) }
    precondition(plan.next(onlineFailure: true) == 60)
    precondition(CallMonitor.State.retrying.canRetry && CallMonitor.State.paused.canRetry)
    for state in [CallMonitor.State.off, .connecting, .listening] {
        precondition(!state.canRetry)
    }
    let monitor = CallMonitor()
    monitor.retryNow()
    precondition(monitor.connection == .off && monitor.control.phase == .offline)
    print("通过：在线连续失败暂停、离线退避、重试入口与关闭状态保护")
    let fake = MockPhone()
    let digits = "13800004567"
    monitor.useStore(first)
    monitor.simulate(fake)
    let previous = monitor.control.revision
    fake.phase = .incoming
    monitor.simulate(fake, ring: true, number: digits)
    monitor.simulate(fake, ring: true)
    precondition(monitor.call.visible && monitor.call.label == "尾号 4567")
    monitor.perform(.dial(digits), revision: previous)
    monitor.ignore(revision: monitor.control.revision)
    monitor.simulate(fake, ring: true)
    precondition(!monitor.call.visible && fake.sent.isEmpty)
    let ring = monitor.control.revision
    monitor.perform(.answer, revision: ring)
    monitor.perform(.answer, revision: ring)
    monitor.perform(.decline, revision: monitor.control.revision)
    precondition(fake.sent == [.answer])
    fake.phase = .idle
    monitor.simulate(fake)
    fake.phase = .active
    monitor.simulate(fake)
    precondition(!monitor.call.visible && monitor.history.isEmpty)
    precondition(monitor.activeSince != nil)
    monitor.perform(.hangUp, revision: monitor.control.revision)
    precondition(fake.sent == [.answer])
    RunLoop.main.run(until: Date().addingTimeInterval(0.85))
    monitor.perform(.decline, revision: ring)
    monitor.perform(.hangUp, revision: monitor.control.revision)
    precondition(fake.sent == [.answer, .hangUp])
    fake.phase = .idle
    monitor.simulate(fake)
    RunLoop.main.run(until: Date().addingTimeInterval(0.55))
    precondition(monitor.activeSince == nil)
    precondition(monitor.history.count == 1 && monitor.history[0].result == "已接通")
    precondition(first.recentCalls.first?.suffix == "4567")
    precondition(first.state("calls_v1")?.contains(digits) == false && second.recentCalls.isEmpty)
    print("通过：被动响铃、忽略、手动接听与挂断、重复点击、乱序状态和记录脱敏")

    fake.phase = .incoming
    monitor.simulate(fake, ring: true, number: digits)
    RunLoop.main.run(until: Date().addingTimeInterval(0.35))
    let prior = monitor.control.revision
    monitor.simulate(fake, ring: true, number: "13800001111")
    monitor.perform(.decline, revision: prior)
    precondition(fake.sent.count == 2)
    monitor.perform(.decline, revision: monitor.control.revision)
    precondition(fake.sent.last == .decline)
    monitor.stop()
    RunLoop.main.run(until: Date().addingTimeInterval(0.85))
    monitor.useStore(second)
    let oldSession = monitor.control.revision
    fake.phase = .idle
    monitor.simulate(fake)
    monitor.perform(.dial(digits), revision: oldSession)
    for bad in ["", "12", "*123#", "1;23", "12+345", "１２３", "1234567890123456", "123\n"] {
        precondition(PhoneAction.number(bad) == nil)
        monitor.perform(.dial(bad), revision: monitor.control.revision)
    }
    precondition(PhoneAction.number("+86 (138) 0000-4567") == "+8613800004567")
    precondition(fake.sent.count == 3)
    let dialRevision = monitor.control.revision
    monitor.perform(.dial(digits), revision: dialRevision)
    monitor.perform(.dial(digits), revision: dialRevision)
    precondition(fake.sent.count == 4 && fake.sent.last == .dial(digits))
    fake.phase = .outgoing
    monitor.simulate(fake)
    RunLoop.main.run(until: Date().addingTimeInterval(0.85))
    let outgoing = monitor.control.revision
    fake.phase = .active
    monitor.perform(.hangUp, revision: outgoing)
    precondition(fake.sent.count == 4)
    fake.phase = .blocked
    monitor.simulate(fake)
    for op in [PhoneAction.answer, .decline, .hangUp, .dial(digits)] {
        monitor.perform(op, revision: monitor.control.revision)
    }
    monitor.stop()
    precondition(fake.sent.count == 4 && second.recentCalls.first?.direction == "去电")
    precondition(second.recentCalls.first?.suffix == "4567")
    precondition(second.recentCalls.first?.result == "监听中断")
    precondition(CallPhase(active: 1, setup: 1, held: 0) == .blocked)
    precondition(CallPhase(active: 1, setup: 0, held: 1) == .blocked)
    precondition(CallPhase(active: 0, setup: -1, held: 0) == .blocked)
    print("通过：手动拒接与拨号、旧会话、号码变化、输入过滤、实时状态复核、多路保护")
    var gate = CallControl()
    gate.update(.incoming)
    let request = gate.revision
    precondition(gate.authorize(.answer, revision: request, live: .incoming))
    gate.timeout(request)
    precondition(gate.pending)
    gate.timeout(gate.revision)
    precondition(!gate.pending && !gate.message.isEmpty)
    let many = (0..<60).map { _ in LocalCall(phase: .incoming, number: digits) }
    second.recentCalls = many
    precondition(second.recentCalls.count == 50)
    monitor.clearHistory()
    precondition(second.recentCalls.isEmpty && !first.recentCalls.isEmpty)
    precondition(!logBuffer.contains(digits))
    print("通过：超时不重发、按设备限量保留与清空记录")
}
