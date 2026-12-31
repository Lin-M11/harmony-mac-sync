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

    func bootstrap(_ page: [Sms]) -> Bool {
        transaction {
            guard page.allSatisfy({ remember($0.handle, stamp: $0.datetime) }) else { return false }
            setState("bootstrap_at", String(Int(Date().timeIntervalSince1970)))
            return state("bootstrap_at") != nil
        }
    }

    // 仅成功新增行的进程有权发通知。失败回滚时保留下一轮重试机会。
    func insertFresh(_ batch: [Sms]) -> [Sms]? {
        var inserted: [Sms] = []
        let ok = transaction {
            for m in batch where !isSeen(m.handle) {
                guard saveMessage(m) else { return false }
                if sqlite3_changes(db) == 1 { inserted.append(m) }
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
