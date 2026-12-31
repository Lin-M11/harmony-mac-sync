import Foundation
import SQLite3

func deviceKey(_ address: String) -> String? {
    let key = address.replacingOccurrences(of: "-", with: "")
        .replacingOccurrences(of: ":", with: "").uppercased()
    guard key.utf8.count == 12, key.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
    return key
}

extension Store {
    // 每部手机一份独立数据库。旧库保留原样，首次升级仅复制给升级前选中的设备。
    static func open(address: String, previous: String, root: String = DB_DIR) -> Store? {
        guard let key = deviceKey(address) else { return nil }
        let fm = FileManager.default
        let directory = URL(fileURLWithPath: root).appendingPathComponent("devices")
        let path = directory.appendingPathComponent(key + ".db")
        let legacy = root + "/messages.db"
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            if fm.fileExists(atPath: legacy) {
                let owner = directory.appendingPathComponent("legacy-owner")
                if !fm.fileExists(atPath: owner.path) {
                    let binding = deviceKey(previous) ?? "unassigned"
                    do { try Data(binding.utf8).write(to: owner, options: .withoutOverwriting) }
                    catch { guard fm.fileExists(atPath: owner.path) else { throw error } }
                }
                if try String(contentsOf: owner, encoding: .utf8) == key,
                   !fm.fileExists(atPath: path.path) {
                    var source: OpaquePointer?
                    defer { sqlite3_close(source) }
                    guard sqlite3_open_v2(legacy, &source, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
                    let temp = directory.appendingPathComponent(UUID().uuidString)
                    defer { try? fm.removeItem(at: temp) }
                    var stmt: OpaquePointer?
                    defer { sqlite3_finalize(stmt) }
                    guard sqlite3_prepare_v2(source, "VACUUM INTO ?", -1, &stmt, nil) == SQLITE_OK,
                          sqlite3_bind_text(stmt, 1, temp.path, -1, SQLITE_TRANSIENT) == SQLITE_OK,
                          sqlite3_step(stmt) == SQLITE_DONE else { return nil }
                    try fm.linkItem(at: temp, to: path)
                }
            }
            return Store(path: path.path)
        } catch {
            emit("无法打开设备数据库，原始数据已保留")
            return nil
        }
    }

    func transaction(_ work: () -> Bool) -> Bool {
        guard exec("BEGIN IMMEDIATE") else { return false }
        if work(), exec("COMMIT") { return true }
        exec("ROLLBACK")
        return false
    }

    /// 仅用于用户明确指定的 CLI --reset。行号可能复用，未读标记须与短信一并清空。
    func resetDeviceData() -> Bool {
        transaction {
            exec("""
            DELETE FROM local_unread;
            DELETE FROM pinned_sender;
            DELETE FROM seen_handle;
            DELETE FROM message;
            DELETE FROM sync_state;
            """)
        }
    }

    func bootstrap(_ page: [Sms]) -> Bool {
        transaction {
            guard page.allSatisfy({ remember($0.handle, stamp: $0.datetime) }) else { return false }
            return setState("bootstrap_at", String(Int(Date().timeIntervalSince1970)))
        }
    }

    // 仅成功新增行的进程有权发通知。失败回滚时保留下一轮重试机会。
    func insertFresh(_ batch: [Sms]) -> [Sms]? {
        var inserted: [Sms] = []
        let ok = transaction {
            for m in batch where !isSeen(m.handle) {
                guard saveMessage(m) else { return false }
                if sqlite3_changes(db) == 1 {
                    guard exec("INSERT OR IGNORE INTO local_unread VALUES (last_insert_rowid())") else { return false }
                    inserted.append(m)
                }
                guard remember(m.handle, stamp: m.datetime) else { return false }
            }
            return true
        }
        return ok ? inserted : nil
    }

    typealias Submit = (String, String, String, @escaping (Bool) -> Void) -> Void

    @discardableResult
    func deliver(_ batch: [Sms], preview: SMSPreview = .codes, submit: Submit) -> Bool {
        guard let inserted = insertFresh(batch) else {
            emit("短信批量入库失败，将在下一轮重试")
            return false
        }
        guard !inserted.isEmpty else { return true }
        emit("  ★ 新短信 \(inserted.count) 条")
        func post(_ title: String, _ subtitle: String, _ body: String, handles: [String]) {
            submit(title, subtitle, body) { [self] submitted in
                guard submitted else { emit("通知未提交，短信已保存"); return }
                for handle in handles { markSubmitted(handle) }
            }
        }
        if inserted.count > 3 {
            post("短信同步", "", "已收到 \(inserted.count) 条新短信", handles: inserted.map(\.handle))
        } else {
            for m in inserted {
                let sender = m.peerName.isEmpty ? m.peerNumber : m.peerName
                let content = preview.content(sender: sender, subtitle: m.peerName.isEmpty ? "" : m.peerNumber,
                                              body: m.body.isEmpty ? m.subject : m.body)
                post(content.title, content.subtitle, content.body, handles: [m.handle])
            }
        }
        return true
    }

    func markSubmitted(_ handle: String) {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "UPDATE message SET notified_at = strftime('%s','now') WHERE handle = ?"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_text(stmt, 1, handle, -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) != SQLITE_DONE { emit("通知提交时间写入失败") }
    }
}

// 列表按新到旧返回。先找已知边界，再取正文，避免连接中断后跨过尚未入库的旧页。
struct InboxScan {
    private var handles = Set<String>()
    private(set) var messages: [Sms] = []
    private(set) var offset = 0
    enum Step: Equatable { case more, complete, incomplete }

    mutating func append(_ page: [Sms], limit: Int?, store: Store) -> Step {
        let before = handles.count
        offset += page.count
        for m in page where handles.insert(m.handle).inserted {
            // 宽窗回退可能越过首次基线，旧历史不能被当成新消息。
            if store.isSeen(m.handle) { return .complete }
            messages.append(m)
        }
        guard let limit, page.count >= limit else { return .complete }
        if handles.count == before || offset > Int(UInt16.max) { return .incomplete }
        return .more
    }
}

func isEmptyListing(_ raw: String) -> Bool {
    let text = raw.lowercased()
    guard let start = text.range(of: "<map-msg-listing"),
          let end = text[start.upperBound...].firstIndex(of: ">") else { return false }
    if text[..<end].last == "/" { return true }
    let body = text[text.index(after: end)...].trimmingCharacters(in: .whitespacesAndNewlines)
    return body.hasPrefix("</map-msg-listing>")
}

/// 本机阅读状态与手机、系统通知相互独立。旧短信没有未读行，升级时自然视为已读。
struct InboxState: Equatable {
    struct Pin: Identifiable, Equatable {
        let number: String
        let name: String
        var id: String { number }
    }
    var unread = Set<Int64>()
    var pins: [Pin] = []

    func pinned(_ number: String) -> Bool { pins.contains { $0.number == number } }
}

extension Store {
    enum InboxAction {
        case unread(Int64, Bool)
        case readThrough(Int64)
        case pin(String, Bool)
    }

    func inboxState() -> InboxState? {
        var state = InboxState()
        var unread: OpaquePointer?
        defer { sqlite3_finalize(unread) }
        guard sqlite3_prepare_v2(db, "SELECT message_id FROM local_unread", -1, &unread, nil) == SQLITE_OK else { return nil }
        var rc = sqlite3_step(unread)
        while rc == SQLITE_ROW {
            state.unread.insert(sqlite3_column_int64(unread, 0))
            rc = sqlite3_step(unread)
        }
        guard rc == SQLITE_DONE else { return nil }
        let sql = """
            SELECT p.number, (SELECT peer_name FROM message WHERE peer_number = p.number ORDER BY id DESC LIMIT 1)
            FROM pinned_sender p ORDER BY p.rowid DESC
            """
        var pins: OpaquePointer?
        defer { sqlite3_finalize(pins) }
        guard sqlite3_prepare_v2(db, sql, -1, &pins, nil) == SQLITE_OK else { return nil }
        rc = sqlite3_step(pins)
        while rc == SQLITE_ROW {
            guard let raw = sqlite3_column_text(pins, 0) else { return nil }
            let number = String(cString: raw)
            let name = sqlite3_column_text(pins, 1).map { String(cString: $0) } ?? ""
            state.pins.append(.init(number: number, name: name.isEmpty ? number : name))
            rc = sqlite3_step(pins)
        }
        return rc == SQLITE_DONE ? state : nil
    }

    func changeInbox(_ action: InboxAction) -> Bool {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql: String
        switch action {
        case .unread(_, true): sql = "INSERT OR IGNORE INTO local_unread SELECT id FROM message WHERE id = ?"
        case .unread(_, false): sql = "DELETE FROM local_unread WHERE message_id = ?"
        case .readThrough: sql = "DELETE FROM local_unread WHERE message_id <= ?"
        case .pin(_, true): sql = "INSERT OR IGNORE INTO pinned_sender SELECT peer_number FROM message WHERE peer_number = ? LIMIT 1"
        case .pin(_, false): sql = "DELETE FROM pinned_sender WHERE number = ?"
        }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        switch action {
        case .unread(let id, _), .readThrough(let id):
            guard sqlite3_bind_int64(stmt, 1, id) == SQLITE_OK else { return false }
        case .pin(let number, _):
            guard !number.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  sqlite3_bind_text(stmt, 1, number, -1, SQLITE_TRANSIENT) == SQLITE_OK else { return false }
        }
        return sqlite3_step(stmt) == SQLITE_DONE
    }
}
