import Foundation

/// CLCC 只认可一通入站、响铃、语音、非会议的电话。未知号码不开放操作。
struct IncomingIdentity: Equatable {
    let index: Int
    let number: String
    var suffix: String { String(number.suffix(4)) }

    init?(_ line: String) {
        guard line.hasPrefix("+CLCC:") else { return nil }
        let fields = line.dropFirst(6).split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard fields.count >= 7, let id = Int(fields[0]), id > 0,
              Array(fields[1...4]) == ["1","4","0","0"],
              fields[5].first == "\"", fields[5].last == "\"",
              ["129","145"].contains(fields[6]) else { return nil }
        let raw = String(fields[5].dropFirst().dropLast())
        let digits = raw.hasPrefix("+") ? String(raw.dropFirst()) : raw
        guard (7...15).contains(digits.utf8.count), digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        index = id
        number = fields[6] == "145" ? "+" + digits : raw
    }
}

/// 所有请求按连接串行。迟到的 OK 不能确认下一次查询。
struct CallCheck {
    enum Action: Equatable { case query, identified(IncomingIdentity), decline, blocked }
    private var pending: UUID?
    private var started: TimeInterval = 0
    private var verifying = false
    private var count = 0
    private var row: IncomingIdentity?
    private(set) var current: IncomingIdentity?
    private(set) var ticket = UUID()
    private var decline: (ring: UUID, started: TimeInterval)?
    var waitingForReply: Bool { pending != nil || decline != nil }

    func needsNewSession(at now: TimeInterval, idle: Bool) -> Bool {
        idle && waitingForReply && now - (decline?.started ?? started) >= 5
    }

    mutating func end() {
        ticket = UUID()
        row = nil
        current = nil
        // 未完成的响应必须先消费，不能跨来电复用。
    }

    mutating func begin(now: TimeInterval) -> Action? {
        end()
        return query(now: now, verify: false)
    }

    private mutating func query(now: TimeInterval, verify: Bool) -> Action? {
        guard !waitingForReply else { return nil }
        pending = ticket
        started = now
        verifying = verify
        count = 0
        row = nil
        return .query
    }

    mutating func confirm(_ id: UUID, now: TimeInterval) -> Action? {
        guard id == ticket, current != nil else { return nil }
        return query(now: now, verify: true)
    }

    mutating func receive(_ line: String, now: TimeInterval) -> Action? {
        guard let id = pending else { return nil }
        if line.hasPrefix("+CLCC:") {
            count += 1
            if id == ticket { row = IncomingIdentity(line) }
            return nil
        }
        guard line == "OK" || line == "ERROR" || line.hasPrefix("+CME ERROR") else { return nil }
        pending = nil
        defer { row = nil }
        guard id == ticket else { return nil }
        guard line == "OK", count == 1, let row, now >= started, now - started <= (verifying ? 1 : 3) else {
            end()
            return .blocked
        }
        if verifying {
            let same = current == row
            end()
            guard same else { return .blocked }
            return .decline
        }
        current = row
        return .identified(row)
    }

    // CHUP 的响应没有请求编号。只有实际发出指令才占用队列，切换来电后只消费旧响应。
    mutating func sentDecline(ring: UUID, now: TimeInterval) {
        decline = (ring, now)
    }

    mutating func completeDecline(_ line: String, ring: UUID, now: TimeInterval) -> Bool {
        guard let request = decline, line == "OK" || line == "ERROR" || line.hasPrefix("+CME ERROR") else {
            return false
        }
        decline = nil
        return line == "OK" && request.ring == ring && (0...4).contains(now - request.started)
    }
}

import Contacts

enum CallerContacts {
    static func key(_ raw: String) -> String? {
        let text = raw.filter { !" ()-".contains($0) }
        let digits = text.hasPrefix("+") ? String(text.dropFirst()) : text
        guard (7...15).contains(digits.count), digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        if text.hasPrefix("+861"), digits.count == 13 { return String(digits.dropFirst(2)) }
        return text
    }

    static func uniqueMatch(_ phone: String, in contacts: [CNContact]) -> CNContact? {
        guard let expected = key(phone) else { return nil }
        let matches = contacts.filter { contact in
            contact.phoneNumbers.contains { key($0.value.stringValue) == expected }
        }
        return matches.count == 1 ? matches[0] : nil
    }

    static func lookup(_ phone: String, completion: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let predicate = CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: phone))
            let keys: [CNKeyDescriptor] = [CNContactPhoneNumbersKey as CNKeyDescriptor,
                CNContactFormatter.descriptorForRequiredKeys(for: .fullName)]
            let contacts = (try? CNContactStore().unifiedContacts(matching: predicate, keysToFetch: keys)) ?? []
            let name = uniqueMatch(phone, in: contacts).flatMap { CNContactFormatter.string(from: $0, style: .fullName) }
            DispatchQueue.main.async { completion(name) }
        }
    }
}
