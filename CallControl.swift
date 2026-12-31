import Foundation

enum CallPhase: String {
    case offline = "未连接"
    case idle = "可以拨号"
    case incoming = "手机来电"
    case outgoing = "正在呼叫"
    case active = "通话中"
    case blocked = "请在手机上处理"

    init(active: Int32, setup: Int32, held: Int32) {
        switch (active, setup, held) {
        case (0, 0, 0): self = .idle
        case (0, 1, 0): self = .incoming
        case (0, 2...3, 0): self = .outgoing
        case (1, 0, 0): self = .active
        default: self = .blocked
        }
    }
}

enum PhoneAction: Equatable {
    case answer, decline, hangUp, dial(String)

    static func number(_ text: String) -> String? {
        let raw = text.filter { !" -()".contains($0) }
        let digits = raw.hasPrefix("+") ? raw.dropFirst() : raw[...]
        guard (3...15).contains(digits.count),
              digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return raw
    }
}

/// 每次状态转换生成新凭证，使旧窗口、旧确认框和重复点击无法操作下一通电话。
struct CallControl {
    private(set) var phase = CallPhase.offline
    private(set) var revision = UUID()
    private(set) var pending = false
    private(set) var message = ""

    mutating func update(_ next: CallPhase) {
        guard next != phase else { return }
        phase = next
        invalidate()
    }

    mutating func invalidate(_ note: String = "") {
        revision = UUID()
        message = note
        pending = false
    }

    mutating func authorize(_ action: PhoneAction, revision id: UUID, live: CallPhase) -> Bool {
        guard revision == id, !pending, phase == live else { return false }
        switch (phase, action) {
        case (.incoming, .answer), (.incoming, .decline), (.active, .hangUp), (.outgoing, .hangUp):
            break
        case (.idle, .dial(let value)):
            guard PhoneAction.number(value) == value else { return false }
        default: return false
        }
        invalidate("等待手机确认…")
        pending = true
        return true
    }

    mutating func timeout(_ id: UUID) {
        guard pending, id == revision else { return }
        invalidate("未收到确认，请查看手机")
    }
}

struct LocalCall: Identifiable, Codable {
    private(set) var id = UUID()
    let started: Date
    let direction: String
    private(set) var suffix: String
    var result: String
    /// 旧条目以及未完整观察到接通和挂断的通话都不补算时长。
    var talkSeconds: Int?
    // 只保留本机通讯录的引用。姓名由当前授权的通讯录提供。
    var contactID: String?

    var durationLabel: String? {
        guard outcome == .answered, let seconds = talkSeconds, seconds >= 0 else { return nil }
        if seconds < 60 { return "\(seconds) 秒" }
        let minutes = seconds / 60
        return String(format: "%d:%02d", minutes, seconds % 60)
    }

    var isMissed: Bool { direction == "来电" && outcome == .missed }

    // 旧记录保留原始文本。新来电用枚举判断结果，避免把显示文案写进状态转换。
    enum Outcome: String {
        case missed = "未接"
        case answered = "已接通"
        case unconfirmed = "拒接未确认"
        case declined = "已拒接"
        case ambiguous = "多路或状态不明"
        case interrupted = "监听中断"
    }
    var outcome: Outcome? {
        get { Outcome(rawValue: result) }
        set { if let newValue { result = newValue.rawValue } }
    }

    init(phase: CallPhase, number: String? = nil) {
        started = Date()
        direction = phase == .incoming ? "来电" : (phase == .outgoing ? "去电" : "通话")
        result = phase == .active ? "已接通" : "未接通"
        suffix = ""
        mask(number)
    }

    func matches(_ search: String, missedOnly: Bool = false, name: String? = nil) -> Bool {
        if missedOnly && !isMissed { return false }
        return search.split(whereSeparator: \.isWhitespace).allSatisfy { term in
            [name ?? "", direction, result, suffix.isEmpty ? "未知号码" : "尾号" + suffix].contains {
                $0.localizedCaseInsensitiveContains(String(term))
            }
        }
    }

    mutating func setDialedSuffix(_ value: String?) {
        if let value, value.count == 4, value.allSatisfy(\.isNumber) { suffix = value }
    }

    mutating func mask(_ number: String?) {
        if let digits = number?.filter(\.isNumber), digits.count >= 7 {
            suffix = String(digits.suffix(4))
        }
    }
}

extension Store {
    var recentCalls: [LocalCall] {
        get {
            guard let json = state("calls_v1") else { return [] }
            return (try? JSONDecoder().decode([LocalCall].self, from: Data(json.utf8))) ?? []
        }
        set { _ = saveCalls(newValue) }
    }

    func saveCalls(_ values: [LocalCall]) -> Bool {
        guard let data = try? JSONEncoder().encode(Array(values.prefix(50))) else { return false }
        return setState("calls_v1", String(decoding: data, as: UTF8.self))
    }
}
