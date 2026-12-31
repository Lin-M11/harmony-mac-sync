import AppKit
import Foundation

/// 只接受紧靠验证词的数字，避免把同一短信里较远的金额、尾号、日期当成验证码。
private enum VerificationCode {
    static let hint = #"(?:验证码|校验码|动态码|动态密码|确认码|安全码|认证码|登录码|短信密码|一次性密码|口令|(?<![a-z])(?:otp|passcode|(?:verification|security|login|sign[- ]?in|authentication|one[- ]time)\s+(?:code|password)|(?<!promo )(?<!zip )(?<!postal )(?<!discount )code)(?![a-z]))"#
    static let sensitive = try! NSRegularExpression(pattern: hint, options: .caseInsensitive)

    static func mayContainCode(_ body: String) -> Bool {
        let text = body.folding(options: .widthInsensitive, locale: nil)
        return sensitive.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static let number = #"(?<![a-z0-9])(?<![0-9][./-])([0-9]{4,8}|[0-9]{3}[ -][0-9]{3})(?![0-9a-z]|[./-][0-9]|\s+[0-9]{3,}|\s*(?:元|年|月|日|秒|分钟|小时|%))"#
    static let rules = [
        hint + #"\s*(?:为|是|为您生成|is)?[\s:：=【\[〈「“"（(]{0,8}"# + number,
        number + #"[】\]〉」”"）)\s]{0,8}(?:(?:为|是)(?:您|你)?的?|is\s+(?:your\s+)?(?:[a-z0-9.-]{1,24}\s+)?)?(?:登录|短信|支付|注册)?"# + hint
    ].map { try! NSRegularExpression(pattern: $0, options: .caseInsensitive) }
}

func firstVerificationCode(in body: String) -> String? {
    let text = body.folding(options: .widthInsensitive, locale: nil)
    let full = NSRange(text.startIndex..., in: text)
    var candidate: String?
    for rule in VerificationCode.rules {
        for result in rule.matches(in: text, range: full) {
            guard let range = Range(result.range(at: 1), in: text) else { continue }
            let code = text[range].filter(\.isNumber)
            if let candidate, candidate != code { return nil }
            candidate = code
        }
    }
    return candidate
}

/// 在内容交给通知中心前处理，通知的标题、副标题和正文使用同一策略。
enum SMSPreview: String, CaseIterable {
    case codes, hidden, full
    static let key = "smsPreview"
    static var saved: SMSPreview {
        let defaults = UserDefaults(suiteName: "com.linlu.harmonysync")
        return SMSPreview(rawValue: defaults?.string(forKey: key) ?? "") ?? .codes
    }

    var label: String {
        switch self {
        case .codes: return "隐藏验证码"
        case .hidden: return "全部隐藏"
        case .full: return "完整显示"
        }
    }

    func content(sender: String, subtitle: String = "", body: String) -> (title: String, subtitle: String, body: String) {
        if self == .hidden { return ("短信同步", "", "收到一条新短信") }
        // 格式未知或同时包含多个码时，不提供复制，预览仍按敏感短信处理。
        if self == .codes, VerificationCode.mayContainCode(body) {
            return (sender, subtitle, "验证码短信 · 正文已隐藏")
        }
        return (sender, subtitle, body)
    }
}

/// 只持有写入时的版本号，不回读通用剪贴板，也不缓存验证码。
final class CodeClipboard {
    static let shared = CodeClipboard(board: .general)
    private let board: NSPasteboard
    private var ownedChange: Int?
    private var timer: DispatchWorkItem?

    init(board: NSPasteboard) { self.board = board }

    func copy(_ code: String, lifetime: TimeInterval = 60) -> Bool {
        guard (4...8).contains(code.utf8.count), code.utf8.allSatisfy({ (48...57).contains($0) }) else { return false }
        timer?.cancel()
        ownedChange = nil
        let version = board.prepareForNewContents(with: .currentHostOnly)
        guard board.setString(code, forType: .string), board.changeCount == version else { return false }
        ownedChange = version
        let work = DispatchWorkItem { [weak self] in
            guard self?.ownedChange == version else { return }
            self?.clearIfOwned()
        }
        timer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + lifetime, execute: work)
        return true
    }

    func clearIfOwned() {
        timer?.cancel()
        timer = nil
        if let ownedChange, board.changeCount == ownedChange { board.clearContents() }
        ownedChange = nil
    }
}

/// 每个词都必须命中，但可以分别出现在姓名、号码和正文。标点按字面匹配。
struct MessageFilter: Hashable {
    let terms: [String]
    let since: Date?
    let codesOnly: Bool

    let sender: String?
    let unread: Set<Int64>?

    init(keyword: String, since: Date?, codesOnly: Bool, sender: String? = nil, unread: Set<Int64>? = nil) {
        self.sender = sender
        self.unread = unread
        terms = keyword.split(whereSeparator: \.isWhitespace).map(String.init)
        self.since = since
        self.codesOnly = codesOnly
    }

    var active: Bool { !terms.isEmpty || since != nil || codesOnly || sender != nil || unread != nil }

    func matches(_ message: StoredMessage) -> Bool {
        if let sender, sender != message.peerNumber { return false }
        if let unread, !unread.contains(message.id) { return false }
        if let since, message.sentAt < since { return false }
        if codesOnly && message.verificationCode == nil { return false }
        return terms.allSatisfy { term in
            if [message.peerNumber, message.peerName, message.body].contains(where: {
                $0.range(of: term, options: [.caseInsensitive, .widthInsensitive]) != nil
            }) { return true }
            guard term.allSatisfy({ $0.isNumber || "+()-".contains($0) }) else { return false }
            let digits = term.filter(\.isNumber)
            return !digits.isEmpty && message.peerNumber.filter(\.isNumber).contains(digits)
        }
    }
}

/// 每个消息窗口使用自己的只读快照。键入时只过滤内存，不占用同步连接。
actor MessageHistory {
    struct Source: Equatable {
        let path: String
        let count: Int
    }

    struct Day: Identifiable {
        let id: Date
        var messages: [StoredMessage]
    }

    private var source: Source?
    private var messages = [StoredMessage]()

    func search(_ next: Source, filter: MessageFilter) throws -> [Day] {
        try Task.checkCancellation()
        if source != next {
            messages = try Store.readHistory(path: next.path).sorted {
                if $0.sentAt == $1.sentAt { return $0.id > $1.id }
                return $0.sentAt > $1.sentAt
            }
            source = next
        }
        let calendar = Calendar.current
        var days = [Day]()
        for message in messages {
            try Task.checkCancellation()
            guard filter.matches(message) else { continue }
            let day = calendar.startOfDay(for: message.sentAt)
            if days.last?.id != day { days.append(Day(id: day, messages: [])) }
            days[days.count - 1].messages.append(message)
        }
        return days
    }
}

extension MessageHistory {
    /// 按短信时间倒序。时间未知、未来时间和刚刚补拉的旧短信不参与快捷复制。
    static func latestCode(in days: [Day], at now: Date) -> String? {
        for day in days {
            for message in day.messages {
                let age = now.timeIntervalSince(message.sentAt)
                if age > 300 { return nil }
                guard age >= 0, parseStamp(message.stamp) != nil,
                      (0...300).contains(now.timeIntervalSince(message.receivedAt)) else { continue }
                if let code = message.verificationCode { return code }
            }
        }
        return nil
    }
}
