import Foundation
import IOBluetooth
import SQLite3
import UserNotifications
import AppKit

// 鸿蒙短信 → Mac 增量同步：引擎
//
// 只同步绑定之后新到达的短信：拉一次收件箱列表 → 与已见 handle 比对 →
// 对新增的取正文 → 落库 → 提交通知。
//
// 这一份是引擎本体，不含入口。两个入口共用它：
//   HarmonyCLI.swift  命令行（跑同步、看日志、各种本地自检）
//   HarmonyApp.swift  SwiftUI 菜单栏应用
//
// 两边用同一个数据库、同一套通知身份，所以同一时刻只该跑一个。

// MARK: - 配置

let CHANNEL_DEFAULT: UInt8 = 26
var pollInterval: Double = 5.0           // 轮询间隔（秒），--interval 可改
var mnsEnabled = true                    // --no-mns 可关掉事件订阅
var bodyProbe = false                    // --body-probe：拿最新一条走一遍取正文的候选写法
let LISTING_LIMIT_DEFAULT: UInt16 = 20   // 每次只取最新的 N 条，--limit 可改
var listingLimit: UInt16 = LISTING_LIMIT_DEFAULT
let MAX_CHUNKS = 80
let STEP_TIMEOUT: Double = 15.0
let CONNECT_TIMEOUT: Double = 8.0        // 单次「建链 + 开通道」的时限，超了就重来
let RETRY_BACKOFF: [Double] = [2, 3, 5, 8, 10, 12]   // 连续失败时的重连节拍，秒

let HOME = NSHomeDirectory()
let DB_DIR = HOME + "/Library/Application Support/HarmonySync"
let LOG_PATH = DB_DIR + "/sync.log"

// 日志：进程内只开一次，先清空再追加。
// 每写一行就重写整份文件在长跑里会越来越慢，追加才跟得上。
private var logFile: FileHandle? = {
    #if REGRESSION || HFP_PROBE
    return nil
    #else
    try? FileManager.default.createDirectory(atPath: DB_DIR, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    FileManager.default.createFile(atPath: LOG_PATH, contents: nil, attributes: [.posixPermissions: 0o600])
    guard let h = FileHandle(forWritingAtPath: LOG_PATH) else { return nil }
    try? h.truncate(atOffset: 0)
    return h
    #endif
}()

var logBuffer = ""                        // 内存里只留最近这些字符，供界面展示
let LOG_BUFFER_LIMIT = 40_000

func emit(_ items: Any...) {
    let line = items.map { String(describing: $0) }.joined(separator: " ")
    let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
    let out = "[\(stamp)] \(line)"
    print(out)
    logBuffer += out + "\n"
    if logBuffer.count > LOG_BUFFER_LIMIT {
        logBuffer = String(logBuffer.suffix(LOG_BUFFER_LIMIT / 2))
    }
    if let h = logFile, let d = (out + "\n").data(using: .utf8) {
        try? h.write(contentsOf: d)
    }
}

func hex(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
}

// MARK: - OBEX 常量

let OBEX_CONNECT: UInt8 = 0x80
let OBEX_GET_FINAL: UInt8 = 0x83
let OBEX_SETPATH: UInt8 = 0x85
let OBEX_PUT_FINAL: UInt8 = 0x82

let HDR_NAME: UInt8 = 0x01
let HDR_TYPE: UInt8 = 0x42
let HDR_TARGET: UInt8 = 0x46
let HDR_BODY: UInt8 = 0x48
let HDR_END_OF_BODY: UInt8 = 0x49
let HDR_APPPARAMS: UInt8 = 0x4C
let HDR_CONNID: UInt8 = 0xCB

let MAS_UUID: [UInt8] = [
    0xBB, 0x58, 0x2B, 0x40, 0x42, 0x0C, 0x11, 0xDB,
    0xB0, 0xDE, 0x08, 0x00, 0x20, 0x0C, 0x9A, 0x66,
]

// MNS 的 128 位 UUID，只在自检里当样例用
let MNS_UUID_128: [UInt8] = [
    0xBB, 0x58, 0x2B, 0x41, 0x42, 0x0C, 0x11, 0xDB,
    0xB0, 0xDE, 0x08, 0x00, 0x20, 0x0C, 0x9A, 0x66,
]

let FOLDER_PATH = ["telecom", "msg", "inbox"]
let LISTING_TYPE = "x-bt/MAP-msg-listing"
let NOTIF_REG_TYPE = "x-bt/MAP-NotificationRegistration"
let MESSAGE_TYPE = "x-bt/message"

func lenHeader(_ id: UInt8, _ value: [UInt8]) -> [UInt8] {
    let total = value.count + 3
    return [id, UInt8((total >> 8) & 0xFF), UInt8(total & 0xFF)] + value
}

func utf16be(_ s: String) -> [UInt8] {
    var out: [UInt8] = []
    for unit in s.utf16 {
        out.append(UInt8((unit >> 8) & 0xFF))
        out.append(UInt8(unit & 0xFF))
    }
    return out
}

func frame(opcode: UInt8, body: [UInt8]) -> [UInt8] {
    let total = 3 + body.count
    return [opcode, UInt8((total >> 8) & 0xFF), UInt8(total & 0xFF)] + body
}

// MARK: - 订阅新消息事件的报文

// 规范要求的头部组合：连接标识 + 类型 + 通知状态，正文放一个填充字节。
// 空正文的 PUT 在 OBEX 里等同删除，所以这个填充字节不能省。
let NOTIF_STATUS_TAG: UInt8 = 0x0E     // 通知状态
let NOTIF_STATUS_ON: UInt8 = 0x01      // 打开
let NOTIF_BODY_FILLER: UInt8 = 0x30    // 规范规定的填充字节

// 订阅新消息事件。规范要求的头部组合是「连接标识 + 类型 + 通知状态 + 填充字节」，
// 这里额外备几种写法兜底。
let SESSION_ID_GUESS: [UInt8] = [0x00, 0x00, 0x00, 0x01]

let NOTIF_VARIANTS = [
    "ConnID + Type + 通知状态 + 填充字节",
    "无 ConnID + Type + 通知状态 + 填充字节",
    "已学到的 ConnID + Type + 通知状态 + 填充字节",
    "ConnID + Name + Type + 通知状态 + 填充字节",
    "ConnID + Type + 通知状态 + Body 填充字节",
]

func notifRequest(variant: Int, learnedConnID: [UInt8]?) -> [UInt8] {
    var body: [UInt8] = []
    if variant == 3 { body += lenHeader(HDR_NAME, Array(NOTIF_REG_TYPE.utf8)) }
    body += lenHeader(HDR_TYPE, Array(NOTIF_REG_TYPE.utf8))
    body += lenHeader(HDR_APPPARAMS, [NOTIF_STATUS_TAG, 0x01, NOTIF_STATUS_ON])
    body += lenHeader(variant == 4 ? HDR_BODY : HDR_END_OF_BODY, [NOTIF_BODY_FILLER])

    var cid: [UInt8]?
    switch variant {
    case 0, 3, 4: cid = SESSION_ID_GUESS
    case 1: cid = nil
    default: cid = learnedConnID
    }
    if let c = cid { body = [HDR_CONNID] + c + body }
    return frame(opcode: OBEX_PUT_FINAL, body: body)
}

// MARK: - 取正文的报文

// 列表接口里的 subject 就是短信正文，但长短信可能被截短。完整正文要按 handle 单独取。
// 请求固定是 GET + Name(handle) + Type，变化的是 handle 的编码与参数标签，
// 这里按可能性备一组候选：命中一种就固定用它，全被拒就退回列表里的摘要。
enum HandleEnc: String {
    case hexUTF8  = "十六进制串按 UTF-8"
    case hexUTF16 = "十六进制串按 UTF-16BE"
    case raw8     = "8 字节大端原始值"
}

func encodeHandle(_ enc: HandleEnc, _ handle: String) -> [UInt8] {
    switch enc {
    case .hexUTF8:  return Array(handle.utf8)
    case .hexUTF16: return utf16be(handle)
    case .raw8:
        let v = UInt64(handle, radix: 16) ?? 0
        return (0..<8).reversed().map { UInt8((v >> (UInt64($0) * 8)) & 0xFF) }
    }
}

// 一组参数写成「标签 + 长度 1 + 取值」。字符集取 UTF-8、不带附件。
struct BodyForm {
    let label: String
    let enc: HandleEnc
    let useType: Bool
    let charset: (tag: UInt8, value: UInt8)?
    let attachment: (tag: UInt8, value: UInt8)?
}

let BODY_FORMS: [BodyForm] = [
    BodyForm(label: "类型 + 字符集与附件参数", enc: .hexUTF8, useType: true,
             charset: (0x14, 0x01), attachment: (0x0A, 0x00)),
    BodyForm(label: "类型 + 只带字符集参数", enc: .hexUTF8, useType: true,
             charset: (0x14, 0x01), attachment: nil),
    BodyForm(label: "类型，不带参数", enc: .hexUTF8, useType: true,
             charset: nil, attachment: nil),
    BodyForm(label: "类型 + 参数按另一组标签", enc: .hexUTF8, useType: true,
             charset: (0x04, 0x01), attachment: (0x14, 0x00)),
    BodyForm(label: "类型 + 参数，handle 按 UTF-16BE", enc: .hexUTF16, useType: true,
             charset: (0x14, 0x01), attachment: (0x0A, 0x00)),
    BodyForm(label: "类型 + 参数，handle 按 8 字节大端原始值", enc: .raw8, useType: true,
             charset: (0x14, 0x01), attachment: (0x0A, 0x00)),
]

func messageBodyRequest(form: BodyForm, handle: String, connID: [UInt8]?) -> [UInt8] {
    var body: [UInt8] = []
    if form.useType { body += lenHeader(HDR_TYPE, Array(MESSAGE_TYPE.utf8)) }
    body += lenHeader(HDR_NAME, encodeHandle(form.enc, handle))
    var ap: [UInt8] = []
    if let c = form.charset { ap += [c.tag, 0x01, c.value] }
    if let a = form.attachment { ap += [a.tag, 0x01, a.value] }
    if !ap.isEmpty { body += lenHeader(HDR_APPPARAMS, ap) }
    if let c = connID { body = [HDR_CONNID] + c + body }
    return frame(opcode: OBEX_GET_FINAL, body: body)
}

/// 正文响应收尾：去掉 UTF-8 BOM 与末尾的填充零字节，再去掉首尾空白。
/// 取回的是完整 bMessage 信封，最后抽出里面的短信正文。
func cleanMessageBody(_ raw: [UInt8]) -> String {
    var bytes = raw
    if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
        bytes.removeFirst(3)
    }
    var text = String(decoding: bytes, as: UTF8.self)
    while let last = text.unicodeScalars.last, last.value == 0 {
        text.unicodeScalars.removeLast()
    }
    return smsText(inBody: text)
}

/// 取回的正文是 OBEX bMessage 信封：
///
///     BEGIN:BMSG / VERSION:1.0 / STATUS:UNREAD / TYPE:SMS_GSM / FOLDER:…
///     BEGIN:VCARD … END:VCARD      ← 发件人
///     BEGIN:BENV / BEGIN:BBODY / CHARSET:UTF-8 / LENGTH:…
///     BEGIN:MSG
///     短信正文
///     END:MSG
///     END:BBODY / END:BENV / END:BMSG
///
/// 显示和通知只要 BEGIN:MSG 与 END:MSG 之间那段。长短信分几段时按顺序接起来。
/// 不含信封头就原样返回；是信封但没有 MSG 段则返回空串，由调用方退回列表里的摘要。
func smsText(inBody raw: String) -> String {
    guard raw.range(of: "BEGIN:BMSG", options: .caseInsensitive) != nil else { return raw }

    let normalized = raw
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")

    var parts: [String] = []
    var rest = normalized[...]
    while let head = rest.range(of: "BEGIN:MSG") {
        let after = rest[head.upperBound...]
        guard let tail = after.range(of: "END:MSG") else {
            parts.append(String(after))
            break
        }
        parts.append(String(after[..<tail.lowerBound]))
        rest = after[tail.upperBound...]
    }
    return parts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
}

// MARK: - 列表解析

struct Sms {
    var handle = ""
    var subject = ""
    var body = ""          // 取回的完整正文；通知与入库都以它为准，空时退回 subject
    var datetime = ""
    var peerNumber = ""
    var peerName = ""
    var isRead = ""
    var type = ""
}

// 列表里 msg 元素的属性名。手机生成的 XML 存在未转义的引号（短信正文里出现
// 英文引号时），XMLParser 会在那一处中断、丢掉后面全部记录，因此按属性名自行扫描。
let LISTING_KEYS = [
    "handle", "subject", "datetime", "sender_name", "sender_addressing",
    "recipient_name", "recipient_addressing", "type", "size", "text",
    "reception_status", "attachment_size", "priority", "read", "sent", "protected",
]

func tagAttributes(_ tag: Substring) -> [String: String] {
    var values: [String: String] = [:]
    for (i, key) in LISTING_KEYS.enumerated() {
        let head = (i == 0 ? "" : " ") + key + "=\""
        guard let kr = tag.range(of: head) else { continue }
        let valueStart = kr.upperBound
        var valueEnd = tag.endIndex
        for other in LISTING_KEYS where other != key {
            if let or = tag.range(of: " " + other + "=\"", range: valueStart..<tag.endIndex),
               or.lowerBound < valueEnd {
                valueEnd = or.lowerBound
            }
        }
        var value = String(tag[valueStart..<valueEnd])
        while let last = value.last, last == "\"" || last == " " { value.removeLast() }
        values[key] = value
    }
    return values
}

/// MAP MaxListCount 和 ListStartOffset 均为两字节大端整数。
func listingParameters(limit: UInt16, offset: UInt16) -> [UInt8] {
    var params: [UInt8] = [0x01, 0x02, UInt8(limit >> 8), UInt8(limit & 0xFF)]
    if offset > 0 { params += [0x02, 0x02, UInt8(offset >> 8), UInt8(offset & 0xFF)] }
    return params
}

func parseListing(_ raw: String) -> [Sms] {
    var text = raw
    if let r = raw.range(of: "<?xml", options: .backwards) {
        text = String(raw[r.lowerBound...])
    }
    var out: [Sms] = []
    var cursor = text.startIndex

    while let tagStart = text.range(of: "<msg ", range: cursor..<text.endIndex) {
        guard let tagEnd = text.range(of: "/>", range: tagStart.upperBound..<text.endIndex) else { break }
        let values = tagAttributes(text[tagStart.upperBound..<tagEnd.lowerBound])

        var m = Sms()
        m.handle = values["handle"] ?? ""
        m.subject = values["subject"] ?? ""
        m.datetime = values["datetime"] ?? ""
        m.peerName = values["sender_name"] ?? ""
        m.peerNumber = values["sender_addressing"] ?? ""
        m.isRead = values["read"] ?? ""
        m.type = values["type"] ?? ""
        if !m.handle.isEmpty { out.append(m) }

        cursor = tagEnd.upperBound
    }
    return out
}

// MAP 的时间戳格式 20261009T104036
func prettyTime(_ stamp: String) -> String {
    let f = DateFormatter()
    f.dateFormat = "yyyyMMdd'T'HHmmss"
    f.timeZone = TimeZone.current
    guard let d = f.date(from: stamp) else { return stamp }
    let out = DateFormatter()
    out.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return out.string(from: d)
}

// MARK: - 存储

let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// 库里的一条短信，界面直接拿去显示。
struct StoredMessage: Identifiable, Hashable {
    let id: Int64
    let handle: String
    let peerNumber: String
    let peerName: String
    let body: String
    let stamp: String
    let receivedAt: Date
    let notified: Bool

    /// 列表里显示的名字：有备注名就用备注名，否则用号码
    var displayName: String { peerName.isEmpty ? peerNumber : peerName }

    /// 短信自带的时间戳（手机侧），解析不出来时退回收到时间
    let sentAt: Date

    /// 正文里认出来的验证码，没有就是 nil
    var verificationCode: String? { firstVerificationCode(in: body) }
}

/// 手机侧时间戳是 `yyyyMMdd'T'HHmmss` 这种紧凑写法。
private let stampFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyyMMdd'T'HHmmss"
    f.timeZone = .autoupdatingCurrent
    return f
}()

func parseStamp(_ raw: String) -> Date? {
    guard raw.count >= 15 else { return nil }
    return stampFormatter.date(from: String(raw.prefix(15)))
}

final class Store {
    var db: OpaquePointer?
    let path: String

    init?(path: String) {
        self.path = path
        guard sqlite3_open(path, &db) == SQLITE_OK else {
            emit("✗ 打不开短信数据库")
            return nil
        }
        sqlite3_busy_timeout(db, 1500)
        guard exec("""
        CREATE TABLE IF NOT EXISTS seen_handle (
          handle      TEXT PRIMARY KEY,
          stamp       TEXT NOT NULL,
          first_seen  INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS message (
          id           INTEGER PRIMARY KEY,
          handle       TEXT NOT NULL UNIQUE,
          peer_number  TEXT,
          peer_name    TEXT,
          body         TEXT,
          stamp        TEXT,
          received_at  INTEGER NOT NULL,
          notified_at  INTEGER
        );
        CREATE INDEX IF NOT EXISTS message_sender ON message(peer_number, id DESC);
        CREATE TABLE IF NOT EXISTS local_unread (message_id INTEGER PRIMARY KEY);
        CREATE TABLE IF NOT EXISTS pinned_sender (number TEXT PRIMARY KEY);
        CREATE TABLE IF NOT EXISTS sync_state (
          key   TEXT PRIMARY KEY,
          value TEXT
        );
        """) else { return nil }
        upgradeStoredBodies()
    }

    /// 早期版本把整段 bMessage 信封当正文存了。这里按同一套解析把库里的旧记录
    /// 还原成短信内容，只需要跑一次。
    private func upgradeStoredBodies() {
        guard state("body_plain_v1") == nil else { return }

        let rows = runMessages("""
            SELECT id, handle, peer_number, peer_name, body, stamp, received_at, notified_at
            FROM message WHERE body LIKE '%BEGIN:BMSG%'
            """) { _ in }

        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        if !rows.isEmpty,
           sqlite3_prepare_v2(db, "UPDATE message SET body = ? WHERE id = ?", -1, &stmt, nil) == SQLITE_OK {
            for m in rows {
                let text = smsText(inBody: m.body)
                guard !text.isEmpty, text != m.body else { continue }
                sqlite3_reset(stmt)
                sqlite3_bind_text(stmt, 1, text, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int64(stmt, 2, m.id)
                sqlite3_step(stmt)
            }
            emit("  库内旧正文已还原成短信内容（\(rows.count) 条）")
        }
        setState("body_plain_v1", "1")
    }

    deinit { sqlite3_close(db) }

    @discardableResult
    func exec(_ sql: String) -> Bool {
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
            sqlite3_free(err)
            emit("数据库操作失败")
            return false
        }
        return true
    }

    func isSeen(_ handle: String) -> Bool {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM seen_handle WHERE handle = ? LIMIT 1", -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, handle, -1, SQLITE_TRANSIENT)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    func remember(_ handle: String, stamp: String) -> Bool {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO seen_handle (handle, stamp, first_seen) VALUES (?, ?, ?)", -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, handle, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, stamp, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 3, Int64(Date().timeIntervalSince1970))
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    func saveMessage(_ m: Sms) -> Bool {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = """
        INSERT OR IGNORE INTO message
          (handle, peer_number, peer_name, body, stamp, received_at, notified_at)
        VALUES (?, ?, ?, ?, ?, ?, NULL)
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, m.handle, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, m.peerNumber, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, m.peerName, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, m.body.isEmpty ? m.subject : m.body, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 5, m.datetime, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 6, Int64(Date().timeIntervalSince1970))
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    func count(_ table: String) -> Int {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM \(table)", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    func state(_ key: String) -> String? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT value FROM sync_state WHERE key = ?", -1, &stmt, nil) == SQLITE_OK else { return nil }
        sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW, let c = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: c)
    }

    @discardableResult
    func setState(_ key: String, _ value: String) -> Bool {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO sync_state (key, value) VALUES (?, ?)", -1, &stmt, nil) == SQLITE_OK,
              sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT) == SQLITE_OK,
              sqlite3_bind_text(stmt, 2, value, -1, SQLITE_TRANSIENT) == SQLITE_OK else { return false }
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    // MARK: 查询（界面用）

    private static func messageRow(_ stmt: OpaquePointer?) -> StoredMessage? {
        guard let stmt else { return nil }
        func text(_ i: Int32) -> String {
            guard let c = sqlite3_column_text(stmt, i) else { return "" }
            return String(cString: c)
        }
        let stamp = text(5)
        let receivedAt = Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(stmt, 6)))
        return StoredMessage(
            id: sqlite3_column_int64(stmt, 0),
            handle: text(1),
            peerNumber: text(2),
            peerName: text(3),
            body: text(4),
            stamp: stamp,
            receivedAt: receivedAt,
            notified: sqlite3_column_type(stmt, 7) != SQLITE_NULL,
            sentAt: parseStamp(stamp) ?? receivedAt)
    }

    private func runMessages(_ sql: String, _ bind: (OpaquePointer?) -> Void) -> [StoredMessage] {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        bind(stmt)
        var out: [StoredMessage] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let m = Self.messageRow(stmt) { out.append(m) }
        }
        return out
    }

    /// 最近 N 条，按收到时间倒序
    func recentMessages(limit: Int) -> [StoredMessage] {
        runMessages("""
            SELECT id, handle, peer_number, peer_name, body, stamp, received_at, notified_at
            FROM message ORDER BY received_at DESC, id DESC LIMIT ?
            """) { sqlite3_bind_int64($0, 1, Int64(limit)) }
    }

    /// 使用独立的只读连接，避免后台查询与主线程的写入事务交错。
    static func readHistory(path: String) throws -> [StoredMessage] {
        var reader: OpaquePointer?
        defer { sqlite3_close(reader) }
        guard sqlite3_open_v2(path, &reader, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw CocoaError(.fileReadUnknown)
        }
        sqlite3_busy_timeout(reader, 1500)
        let sql = "SELECT id, handle, peer_number, peer_name, body, stamp, received_at, notified_at FROM message"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(reader, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw CocoaError(.fileReadUnknown)
        }
        var records = [StoredMessage]()
        while true {
            try Task.checkCancellation()
            switch sqlite3_step(stmt) {
            case SQLITE_DONE: return records
            case SQLITE_ROW:
                if let record = messageRow(stmt) { records.append(record) }
            default: throw CocoaError(.fileReadUnknown)
            }
        }
    }

    /// 库里最新一条的收到时间
    func lastReceivedAt() -> Date? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT MAX(received_at) FROM message", -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW,
              sqlite3_column_type(stmt, 0) != SQLITE_NULL else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(stmt, 0)))
    }

}

// MARK: - 通知

/// 以 App 的名义弹系统通知：走通知中心，通知里显示 App 名称与图标，
/// 通知中心里也能翻到。放在 .app 包里运行才有这个身份。
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()

    private var usable: Bool { Bundle.main.bundleIdentifier != nil }
    private var authAnswered = false

    func prepare(activate: Bool = false) {
        guard usable else {
            emit("  通知：当前不是 App 包，退回脚本方式")
            return
        }
        // 以 App 的身份连上窗口服务：通知中心是按「App」来认身份与授权的
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        // 只有在需要让用户看到系统询问时才抢焦点，日常同步不动用户当前窗口
        if activate { app.activate(ignoringOtherApps: true) }

        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, err in
            DispatchQueue.main.async {
                self?.authAnswered = true
                if let err = err {
                    emit("  ⚠ 通知授权出错：\(err.localizedDescription)")
                } else if granted {
                    emit("  ✓ 通知已授权")
                } else {
                    emit("  ⚠ 通知未授权，到「系统设置 → 通知」里打开")
                }
            }
        }
    }

    /// 等授权询问有回音。系统询问要用户点一下，给足时间。
    func waitForAuthorization(seconds: Double) {
        let deadline = Date().addingTimeInterval(seconds)
        while !authAnswered && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        if !authAnswered { emit("  · 授权询问没有回应，按当前状态继续") }
    }

    /// 把当前的授权状态读出来，好确认授权是否到位
    func reportSettings() {
        let sem = DispatchSemaphore(value: 0)
        var text = "读不到"
        UNUserNotificationCenter.current().getNotificationSettings { s in
            switch s.authorizationStatus {
            case .notDetermined: text = "未决定（还没问过，或询问被跳过）"
            case .denied:        text = "已拒绝"
            case .authorized:    text = "已允许"
            case .provisional:   text = "临时允许（安静投递）"
            case .ephemeral:     text = "临时"
            @unknown default:    text = "未知"
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 3)
        emit("  通知授权状态：\(text)")
    }

    /// 程序在前台时也把横幅放出来，不要静默吞掉
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    func post(title: String, subtitle: String, body: String, thread: String = "",
              completion: @escaping (Bool) -> Void = { _ in }) {
        guard usable else {
            completion(scriptNotify(title: title, body: body))
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        if !subtitle.isEmpty { content.subtitle = subtitle }
        content.body = body.isEmpty ? "（无正文）" : body
        content.sound = .default
        // 同一个发件人的通知归到一组，像聊天 App 那样叠起来
        if !thread.isEmpty { content.threadIdentifier = thread }
        content.userInfo = ["title": title, "subtitle": subtitle]

        let req = UNNotificationRequest(identifier: UUID().uuidString,
                                        content: content,
                                        trigger: nil)
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard [.authorized, .provisional].contains(settings.authorizationStatus) else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            center.add(req) { error in
                DispatchQueue.main.async { completion(error == nil) }
            }
        }
    }
}

/// 没有 App 身份时的退路
func scriptNotify(title: String, body: String) -> Bool {
    func quoted(_ s: String) -> String {
        let escaped = s.replacingOccurrences(of: "\\", with: "\\\\")
                       .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"" + escaped + "\""
    }
    let script = "display notification \(quoted(body)) with title \(quoted(title)) sound name \"default\""
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    // 正文通过管道交给脚本，避免出现在进程参数或脚本错误输出中。
    let input = Pipe()
    p.standardInput = input
    p.standardError = FileHandle.nullDevice
    do {
        try p.run()
        try input.fileHandleForWriting.write(contentsOf: Data(script.utf8))
        try input.fileHandleForWriting.close()
        p.waitUntilExit()
        return p.terminationStatus == 0
    } catch { return false }
}

func notify(title: String, body: String, subtitle: String = "", thread: String = "") {
    Notifier.shared.post(title: title, subtitle: subtitle, body: body, thread: thread)
}
// MARK: - OBEX 报文解析

func parseObexHeaders(_ bytes: [UInt8]) -> [(UInt8, [UInt8])] {
    var out: [(UInt8, [UInt8])] = []
    var i = 3
    while i < bytes.count {
        let id = bytes[i]
        switch id & 0xC0 {
        case 0x00:
            guard i + 1 < bytes.count else { return out }
            out.append((id, [bytes[i + 1]]))
            i += 2
        case 0x40:
            guard i + 2 < bytes.count else { return out }
            let len = Int(bytes[i + 1]) << 8 | Int(bytes[i + 2])
            guard len >= 3, i + len <= bytes.count else { return out }
            out.append((id, Array(bytes[(i + 3)..<(i + len)])))
            i += len
        case 0x80:
            guard i + 2 < bytes.count else { return out }
            out.append((id, [bytes[i + 1], bytes[i + 2]]))
            i += 3
        default:
            guard i + 4 < bytes.count else { return out }
            out.append((id, Array(bytes[(i + 1)...(i + 4)])))
            i += 5
        }
    }
    return out
}

// 从 AppParams 里取一个标签的值（格式：标签 1 字节 + 长度 1 字节 + 值）
func appParam(_ data: [UInt8], tag: UInt8) -> UInt8? {
    var i = 0
    while i + 1 < data.count {
        let t = data[i]
        let len = Int(data[i + 1])
        guard i + 2 + len <= data.count else { return nil }
        if t == tag, len >= 1 { return data[i + 2] }
        i += 2 + len
    }
    return nil
}

// MARK: - MNS 服务端

let MNS_UUID16: UInt16 = 0x1133
let MAP_PROFILE_UUID16: UInt16 = 0x1134
let L2CAP_UUID16: UInt16 = 0x0100
let RFCOMM_UUID16: UInt16 = 0x0003
let OBEX_UUID16: UInt16 = 0x0008
let BROWSE_GROUP_UUID16: UInt16 = 0x1002
let MNS_RFCOMM_CHANNEL: UInt8 = 10      // 期望值，被占用时系统会另分配
let EVENT_REPORT_TYPE = "x-bt/map-event-report"

// 数字元素的写法。SDP 规范允许几种表达方式，本机 SDP 服务器认哪一种要靠试。
enum NumStyle: String {
    case dictSize  = "完整字典"
    case dictPlain = "简写字典"
    case typed     = "显式构造"
    case number    = "裸 NSNumber"
}

func bytesToUInt(_ b: [UInt8]) -> UInt32 {
    b.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
}

func sdpSizeDescriptor(for count: Int) -> UInt8 {
    switch count {
    case 1: return 0
    case 2: return 1
    case 4: return 2
    case 8: return 3
    case 16: return 4
    default: return 0
    }
}

func sdpNumber(_ bytes: [UInt8], style: NumStyle) -> Any {
    switch style {
    case .dictSize:
        return ["DataElementType": 1, "DataElementSize": bytes.count,
                "DataElementValue": Data(bytes)] as [String: Any]
    case .dictPlain:
        return ["DataElementType": 1, "DataElementValue": Data(bytes)] as [String: Any]
    case .typed:
        if let e = IOBluetoothSDPDataElement.withType(
            1, sizeDescriptor: sdpSizeDescriptor(for: bytes.count),
            size: UInt32(bytes.count), value: NSNumber(value: bytesToUInt(bytes))) {
            return e
        }
        return Data(bytes)
    case .number:
        return NSNumber(value: bytesToUInt(bytes))
    }
}

// 协议栈的写法。本机 SDP 服务器对「数组套数组」的接受程度不确定，两种都备着。
enum PdlStyle: String {
    case nestedDict = "嵌套数组"
    case uuidOnly = "仅 UUID"
}

func mnsServiceDict(channel: UInt8, num: NumStyle, style: PdlStyle,
                    includeProfile: Bool = true, name: String = "MAP MNS") -> [String: Any] {
    let l2capU = IOBluetoothSDPUUID(uuid16: L2CAP_UUID16)!
    let rfcommU = IOBluetoothSDPUUID(uuid16: RFCOMM_UUID16)!
    let obexU = IOBluetoothSDPUUID(uuid16: OBEX_UUID16)!

    var dict: [String: Any] = [
        "0001 ServiceClassIDList": [IOBluetoothSDPUUID(uuid16: MNS_UUID16)!],
        "0005 BrowseGroupList": [IOBluetoothSDPUUID(uuid16: BROWSE_GROUP_UUID16)!],
        "0100 ServiceName": name,
        // 低两位：Notification Registration + Notification
        "0317 SupportedFeatures": sdpNumber([0x00, 0x00, 0x00, 0x03], style: num),
    ]

    switch style {
    case .nestedDict:
        dict["0004 ProtocolDescriptorList"] = [
            [l2capU, sdpNumber([0x00, 0x03], style: num)],
            [rfcommU, sdpNumber([channel], style: num)],
            [obexU],
        ] as [Any]
    case .uuidOnly:
        dict["0004 ProtocolDescriptorList"] = [[l2capU], [rfcommU], [obexU]] as [Any]
    }

    if includeProfile {
        dict["0009 BluetoothProfileDescriptorList"] = [
            [IOBluetoothSDPUUID(uuid16: MAP_PROFILE_UUID16)!, sdpNumber([0x01, 0x02], style: num)]
        ] as [Any]
    }
    return dict
}

// 读回记录里实际存在的属性 ID，用来判断发布有没有丢东西
func sdpAttrIDs(_ rec: IOBluetoothSDPServiceRecord) -> String {
    let a = rec.attributes ?? [:]
    var out: [String] = []
    for k in a.keys {
        if let n = k as? NSNumber { out.append(String(format: "%04X", n.uint16Value)) }
    }
    return out.sorted().joined(separator: ",")
}

// 从事件报告正文里取 <event .../> 的属性。
// 手机生成的 XML 不保证把正文里的引号转义，所以按属性名扫描，不交给 XMLParser。
func parseEventReport(_ xml: String) -> String {
    guard let start = xml.range(of: "<event") else { return "" }
    let rest = xml[start.upperBound...]
    let end = rest.range(of: ">")?.lowerBound ?? rest.endIndex
    let tag = String(rest[..<end])

    func attr(_ name: String) -> String? {
        for quote in ["\"", "'"] {
            // 前面锚一个空格，避免 msg_type 被当成 type、old_folder 被当成 folder
            let needle = " " + name + "=" + quote
            guard let r = tag.range(of: needle) else { continue }
            let tail = tag[r.upperBound...]
            guard let close = tail.range(of: quote) else { continue }
            return String(tail[..<close.lowerBound])
        }
        return nil
    }

    var parts = ["type=\(attr("type") ?? "?")"]
    if let h = attr("handle") { parts.append("handle=\(h)") }
    if let f = attr("folder") { parts.append("folder=\(f)") }
    if let m = attr("msg_type") { parts.append("msg_type=\(m)") }
    return parts.joined(separator: " ")
}

// MNS 侧对一包报文的判定结果。抽成纯逻辑，就能脱开蓝牙用合成报文自检。
struct MnsDecision {
    var code: UInt8
    var lines: [String]
    var event: String?
    var close = false
}

func mnsDecide(_ packet: [UInt8], connID: inout [UInt8]) -> MnsDecision {
    guard let op = packet.first else { return MnsDecision(code: 0xA0, lines: []) }
    let headers = parseObexHeaders(packet)
    let type = headers.first { $0.0 == HDR_TYPE }.map { String(decoding: $0.1, as: UTF8.self) } ?? ""
    var body: [UInt8] = []
    for (id, v) in headers where id == HDR_BODY || id == HDR_END_OF_BODY { body += v }
    var appParams: [UInt8] = []
    for (id, v) in headers where id == HDR_APPPARAMS { appParams += v }

    switch op & 0x7F {
    case 0x00:
        // 手机若在 Connect 里给了会话号，后面就用它的
        if let v = headers.first(where: { $0.0 == HDR_CONNID })?.1 { connID = v }
        return MnsDecision(code: 0xA0, lines: ["← CONNECT（\(packet.count) 字节）  会话号 \(hex(connID))"])

    case 0x02:
        if type.lowercased().contains("map-event-report") {
            let report = parseEventReport(String(decoding: body, as: UTF8.self))
            var detail = report.isEmpty ? "（正文 \(body.count) 字节）" : report
            if let masID = appParam(appParams, tag: 0x0F) { detail += "  MAS实例=\(masID)" }
            return MnsDecision(code: 0xA0, lines: ["★ 事件报告：\(detail)"], event: detail)
        }
        return MnsDecision(code: 0xA0,
                           lines: ["← PUT  Type=\(type.isEmpty ? "?" : type)  Body \(body.count) 字节"])

    case 0x01:
        return MnsDecision(code: 0xA0, lines: ["← DISCONNECT"], close: true)

    default:
        return MnsDecision(code: 0xA0, lines: ["← 未知操作 0x\(String(format: "%02X", op))"])
    }
}

// 手机推事件时连上来的那条通道
final class MnsChannel: NSObject, IOBluetoothRFCOMMChannelDelegate {
    let channel: IOBluetoothRFCOMMChannel
    let onEvent: (String) -> Void
    var rx: [UInt8] = []
    var connID: [UInt8] = [0x00, 0x00, 0x00, 0x01]

    init(channel: IOBluetoothRFCOMMChannel, onEvent: @escaping (String) -> Void) {
        self.channel = channel
        self.onEvent = onEvent
        super.init()
    }

    func start() {
        _ = channel.setDelegate(self)
        emit("  [MNS] 手机已连上（通道 \(channel.getID())），等事件…")
    }

    func rfcommChannelData(_ ch: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        rx += Array(UnsafeRawBufferPointer(start: dataPointer, count: dataLength))
        while rx.count >= 3 {
            let len = Int(rx[1]) << 8 | Int(rx[2])
            guard len >= 3 else {
                emit("  [MNS] 报文长度异常 \(len)，丢弃缓冲")
                rx.removeAll()
                return
            }
            guard rx.count >= len else { break }
            let packet = Array(rx[0..<len])
            rx.removeFirst(len)
            handle(packet)
        }
    }

    func handle(_ packet: [UInt8]) {
        let d = mnsDecide(packet, connID: &connID)
        if d.event != nil { emit("  [MNS] 收到消息事件") }
        respond(d.code)
        if let e = d.event { onEvent(e) }
        if d.close { _ = channel.close() }
    }

    func respond(_ code: UInt8) {
        let body: [UInt8] = [HDR_CONNID] + connID
        var buf = frame(opcode: code, body: body)
        let rc = channel.writeSync(&buf, length: UInt16(buf.count))
        if rc != kIOReturnSuccess { emit("  [MNS] ✗ 应答写入返回码 \(rc)") }
    }

    func rfcommChannelClosed(_ ch: IOBluetoothRFCOMMChannel!) {
        emit("  [MNS] 手机断开了事件通道")
    }
}

final class MnsServer: NSObject {
    var record: IOBluetoothSDPServiceRecord?
    var notifications: [IOBluetoothUserNotification] = []
    var channels: [MnsChannel] = []
    var onEvent: (String) -> Void = { _ in }
    var channelID: BluetoothRFCOMMChannelID = 0
    var expectedDevice: String?
    private var stopped = false
    var incomingCount = 0

    // 候选写法：数字元素的表达方式 × 协议栈的表达方式。
    // 数字元素只用本机 SDP 服务器接受得了的两类：完整字典、简写字典。
    let CANDIDATES: [(NumStyle, PdlStyle, Bool)] = [
        (.dictSize, .nestedDict, true),
        (.dictPlain, .nestedDict, true),
        (.dictSize, .nestedDict, false),
        (.dictPlain, .nestedDict, false),
    ]

    func start(onEvent: @escaping (String) -> Void) {
        self.onEvent = onEvent
        stopped = false
        for (index, cand) in CANDIDATES.enumerated() {
            let label = "写法 \(index + 1)（\(cand.0.rawValue) + \(cand.1.rawValue)\(cand.2 ? " + Profile" : "")）"
            let dict = mnsServiceDict(channel: MNS_RFCOMM_CHANNEL, num: cand.0,
                                      style: cand.1, includeProfile: cand.2)
            guard let rec = IOBluetoothSDPServiceRecord.publishedServiceRecord(with: dict) else {
                emit("  [MNS] \(label) 发布返回空")
                continue
            }
            // 发布是异步的，先让它落定再读回
            RunLoop.current.run(until: Date().addingTimeInterval(1.2))

            var cid: BluetoothRFCOMMChannelID = 0
            let ok = rec.getRFCOMMChannelID(&cid) == kIOReturnSuccess
            let hasPDL = rec.getAttributeDataElement(BluetoothSDPServiceAttributeID(0x0004)) != nil
            emit("  [MNS] \(label) 属性 [\(sdpAttrIDs(rec))]  协议栈 \(hasPDL ? "有" : "没有")  通道 \(ok ? String(cid) : "读不到")")

            if stopped { _ = rec.remove(); return }
            if ok && cid != 0 {
                record = rec
                channelID = cid
                emit("  [MNS] ✓ 采用\(label)，RFCOMM 通道 \(cid)")
                break
            }
            _ = rec.remove()
        }

        guard record != nil else {
            emit("  [MNS] ✗ 本机 SDP 服务器没接受这 \(CANDIDATES.count) 种候选写法")
            return
        }

        // 只接管已发布的入站通道，避免抢走同一手机的 HFP 等其他会话。
        if let n = IOBluetoothRFCOMMChannel.register(
            forChannelOpenNotifications: self,
            selector: #selector(incoming(_:channel:)),
            withChannelID: channelID,
            direction: kIOBluetoothUserNotificationChannelDirectionIncoming) {
            notifications.append(n)
        }
        if notifications.isEmpty {
            emit("  [MNS] ✗ 入站监听注册失败")
        } else {
            emit("  [MNS] 已监听通道 \(channelID)，等手机回连")
        }
    }

    /// 撤掉 SDP 记录与入站监听，并关掉已经接上的通道。
    func stop() {
        stopped = true
        for n in notifications { n.unregister() }
        notifications.removeAll()
        for c in channels { _ = c.channel.close() }
        channels.removeAll()
        if let r = record { _ = r.remove() }
        record = nil
        channelID = 0
        incomingCount = 0
        emit("  [MNS] 已停止监听")
    }

    @objc func incoming(_ note: IOBluetoothUserNotification!, channel: IOBluetoothRFCOMMChannel!) {
        guard let ch = channel else { return }
        if let expected = expectedDevice {
            guard let remote = ch.getDevice()?.addressString,
                  let key = deviceKey(remote), key == deviceKey(expected) else { return }
        }
        let id = ch.getID()
        guard !stopped, id == channelID else { return }
        channels.removeAll { !$0.channel.isOpen() }
        guard !channels.contains(where: { $0.channel === ch }) else { return }
        incomingCount += 1
        emit("")
        emit("  [MNS] 有设备连进来了（通道 \(id)）")
        let mc = MnsChannel(channel: ch, onEvent: onEvent)
        channels.append(mc)
        mc.start()
    }
}

// MARK: - 同步主体

/// 把建链操作与轮询调度分开，离线回归可以模拟设备离开和返回。
protocol MAPDevice {
    func isConnected() -> Bool
    func connectBase(_ delegate: Sync) -> IOReturn
    func openMAP(_ channel: inout IOBluetoothRFCOMMChannel?, id: UInt8, delegate: Sync) -> IOReturn
}

extension IOBluetoothDevice: MAPDevice {
    func connectBase(_ delegate: Sync) -> IOReturn { openConnection(delegate) }
    func openMAP(_ channel: inout IOBluetoothRFCOMMChannel?, id: UInt8, delegate: Sync) -> IOReturn {
        openRFCOMMChannelAsync(&channel, withChannelID: id, delegate: delegate)
    }
}

final class Sync: NSObject, IOBluetoothRFCOMMChannelDelegate, IOBluetoothDeviceAsyncCallbacks {
    let store: Store
    let device: MAPDevice
    let channelID: BluetoothRFCOMMChannelID
    let once: Bool

    var channel: IOBluetoothRFCOMMChannel?
    var connectionID: [UInt8]?
    var rxBuffer: [UInt8] = []
    var token = 0
    var acc: [UInt8] = []
    var chunks = 0

    enum Phase { case connect, subscribe, setpath, listing, body, idle }
    var phase: Phase = .connect
    var pathIndex = 0
    var listingParamsSupported: Bool? = nil   // nil = 还没试出来
    var listingTriedFallback = false
    var scan = InboxScan()
    private var wideFallback = false
    private var incompleteScan = false
    var bodyQueue: [Sms] = []                 // 本轮待取正文的新短信
    var bodyIndex = 0
    var bodyVariant = 0                       // 当前用第几种写法
    var bodyVariantConfirmed = false
    var messageBodySupported: Bool? = nil     // nil = 还没试出来
    var pollCount = 0
    var notifVariant = 0
    var notifSupported: Bool? = nil           // nil = 还没试出来
    var awaiting = false
    var pendingPoll: DispatchWorkItem?
    private var immediatePollPending = false
    private var pendingReconnect: DispatchWorkItem?
    var preview = SMSPreview.saved

    enum PollResult { case success, incomplete, invalidListing, writeFailed }

    // 界面挂上来的钩子
    var onLinkChange: ((Bool) -> Void)?      // 通道开 / 关
    var onPoll: ((PollResult) -> Void)?
    private var stopped = false              // 用户主动断开后停在断开态

    // 建链这一段的状态。手机离开再回来时，基带是断的，
    // 打开通道的回调可能一直不来；下面这三样就是用来把这种情况收住的。
    private var connectWatchdog: DispatchWorkItem?   // 单次建链的时限
    private var pendingOpen: IOBluetoothRFCOMMChannel?  // 正在等打开回调的那条通道
    private var awaitingBase = false
    private var connectAttempt = 0           // 建链轮次编号，用来丢掉过期回调
    private var retryStep = 0                // 连续失败次数，决定下一拍等多久

    init(store: Store, device: MAPDevice, channelID: BluetoothRFCOMMChannelID, once: Bool) {
        self.store = store
        self.device = device
        self.channelID = channelID
        self.once = once
        super.init()
    }

    func start() {
        stopped = false
        openSession()
    }

    /// 主动断开：关掉通道、撤掉待跑的轮询，之后停在断开态。
    func stop() {
        stopped = true
        connectWatchdog?.cancel()
        connectWatchdog = nil
        connectAttempt += 1
        token += 1
        pendingReconnect?.cancel()
        pendingReconnect = nil
        pendingPoll?.cancel()
        pendingPoll = nil
        immediatePollPending = false
        let old = channel
        channel = nil
        pendingOpen = nil
        awaitingBase = false
        awaiting = false
        if let old {
            _ = old.setDelegate(nil)
            _ = old.close()
        }
        phase = .idle
        emit("已断开链路")
        onLinkChange?(false)
    }

    private func openSession() {
        guard !stopped else { return }
        pendingReconnect?.cancel()
        pendingReconnect = nil
        incompleteScan = false
        connectionID = nil
        rxBuffer.removeAll()
        acc = []
        chunks = 0
        phase = .connect
        pathIndex = 0
        listingTriedFallback = false
        wideFallback = false
        scan = InboxScan()
        immediatePollPending = false
        bodyQueue = []
        bodyIndex = 0
        bodyVariant = 0
        bodyVariantConfirmed = false
        messageBodySupported = nil

        // 先把上一条通道摘下来再关：关掉的旧通道会回调 rfcommChannelClosed，
        // 那时 channel 已经不是它了，回调会被丢掉，不会把新的一轮又带偏。
        let old = channel
        channel = nil
        pendingOpen = nil
        awaitingBase = false
        awaiting = false
        if let old {
            _ = old.setDelegate(nil)
            _ = old.close()
        }

        connectAttempt += 1
        let attempt = connectAttempt
        armConnectWatchdog(attempt: attempt)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard !self.stopped, attempt == self.connectAttempt else { return }
            self.beginConnect(attempt: attempt)
        }
    }

    /// 建链第一步：先把基带（ACL）接上，再开 RFCOMM。
    /// 手机离开再回来时基带是断的，把 RFCOMM 直接压在断掉的基带上，打开回调可能一直不来。
    func beginConnect(attempt: Int) {
        guard !stopped, attempt == connectAttempt, phase == .connect else { return }

        // ACL 可能与通话监听共用，重试仅重建 MAP 通道。
        if device.isConnected() {
            openRFCOMM(attempt: attempt)
            return
        }

        emit("  基带未连接，先建立 ACL")
        awaitingBase = true
        let rc = device.connectBase(self)
        if rc != kIOReturnSuccess {
            emit("✗ ACL 建链返回码 \(rc)")
            scheduleReconnect()
        }
        // 返回成功就等 connectionComplete 回调
    }

    func openRFCOMM(attempt: Int) {
        guard !stopped, attempt == connectAttempt, phase == .connect else { return }
        var ch: IOBluetoothRFCOMMChannel? = nil
        let rc = device.openMAP(&ch, id: channelID, delegate: self)
        guard rc == kIOReturnSuccess else {
            emit("✗ 打开通道返回码 \(rc)")
            if let ch { _ = ch.close() }
            channel = nil
            scheduleReconnect()
            return
        }
        channel = ch
        pendingOpen = ch
    }

    /// 单次建链的时限。打开通道的回调迟迟不来时，靠它把这一轮收掉重来；
    /// 有这道兜底，建链这一段无论回调来不来都有出口。
    func armConnectWatchdog(attempt: Int) {
        connectWatchdog?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard !self.stopped, attempt == self.connectAttempt, self.phase == .connect else { return }
            emit("  ⏱ 建链超时（\(Int(CONNECT_TIMEOUT)) 秒），重来")
            self.scheduleReconnect()
        }
        connectWatchdog = item
        DispatchQueue.main.asyncAfter(deadline: .now() + CONNECT_TIMEOUT, execute: item)
    }

    // IOBluetoothDeviceAsyncCallbacks：openConnection 的结果落在这里
    func connectionComplete(_ dev: IOBluetoothDevice!, status: IOReturn) {
        // 手动重试可能早于旧连接回调。新一轮尚未请求 ACL 时，不能提前打开通道。
        guard !stopped, phase == .connect, awaitingBase, channel == nil, pendingOpen == nil else { return }
        awaitingBase = false
        guard status == kIOReturnSuccess else {
            emit("✗ ACL 建链失败 status=\(status)")
            scheduleReconnect()
            return
        }
        emit("  ACL 已建立")
        openRFCOMM(attempt: connectAttempt)
    }

    func remoteNameRequestComplete(_ device: IOBluetoothDevice!, status: IOReturn) {}
    func sdpQueryComplete(_ device: IOBluetoothDevice!, status: IOReturn) {}

    func rfcommChannelOpenComplete(_ ch: IOBluetoothRFCOMMChannel!, status: IOReturn) {
        guard !stopped else { return }
        guard let opened = ch, opened === pendingOpen else { return }   // 上一轮迟到的回调，丢掉
        guard status == kIOReturnSuccess else {
            emit("✗ 通道打开失败 status=\(status)")
            scheduleReconnect()
            return
        }
        pendingOpen = nil
        connectWatchdog?.cancel()
        connectWatchdog = nil
        var body: [UInt8] = [0x10, 0x00, 0xFF, 0xFF]
        body += lenHeader(HDR_TARGET, MAS_UUID)
        send(frame(opcode: OBEX_CONNECT, body: body), note: "Connect")
    }

    func rfcommChannelClosed(_ ch: IOBluetoothRFCOMMChannel!) {
        guard let closed = ch, closed === channel else { return }       // 换过通道后的旧回调，丢掉
        emit("通道已关闭")
        guard !stopped else { return }
        guard phase != .idle else { return }
        scheduleReconnect()
    }

    /// 重连节拍：连着失败就一次比一次等得久，连上之后回到最快那一档。
    /// phase 落在 .idle 就说明已经排在队里了，重复的调用直接忽略，
    /// 免得同一时刻开出两条通道、互相把对方的回调搅乱。
    func scheduleReconnect() {
        guard !stopped else { return }
        guard phase != .idle else { return }
        connectWatchdog?.cancel()
        connectWatchdog = nil
        pendingOpen = nil
        awaitingBase = false
        awaiting = false
        phase = .idle
        pendingPoll?.cancel()
        pendingPoll = nil
        onLinkChange?(false)
        connectAttempt += 1
        token += 1                                    // 让在途的超时计时器失效
        let delay = RETRY_BACKOFF[min(retryStep, RETRY_BACKOFF.count - 1)]
        retryStep += 1
        emit("  \(Int(delay)) 秒后重连（第 \(retryStep) 次）")
        let attempt = connectAttempt
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped, self.phase == .idle, attempt == self.connectAttempt else { return }
            self.openSession()
        }
        pendingReconnect = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: 发送

    func withConnID(_ body: [UInt8]) -> [UInt8] {
        guard let cid = connectionID else { return body }
        return [HDR_CONNID] + cid + body
    }

    func send(_ packet: [UInt8], note: String, resetAcc: Bool = true) {
        emit("→ \(note)（\(packet.count) 字节）")
        if resetAcc { acc = []; chunks = 0 }
        awaiting = true
        token += 1
        armTimeout()
        write(packet)
    }

    func armTimeout() {
        let t = token
        DispatchQueue.main.asyncAfter(deadline: .now() + STEP_TIMEOUT) {
            guard !self.stopped else { return }
            guard t == self.token else { return }
            guard self.phase != .idle else { return }   // 已经在重连队列里了
            emit("  ⏱ 无响应，重连")
            self.scheduleReconnect()
        }
    }

    func write(_ bytes: [UInt8]) {
        var buf = bytes
        let rc = channel?.writeSync(&buf, length: UInt16(buf.count))
        if rc != kIOReturnSuccess {
            emit("  ✗ 写入返回码 \(String(describing: rc))")
            scheduleReconnect()
        }
    }

    func sendSetPath(_ folder: String) {
        // SETPATH 不携带 Connection ID
        var body: [UInt8] = [0x00, 0x00]
        body += lenHeader(HDR_NAME, utf16be(folder))
        send(frame(opcode: OBEX_SETPATH, body: body), note: "SETPATH \(folder)")
    }

    func sendNotifRegistration() {
        let packet = notifRequest(variant: notifVariant, learnedConnID: connectionID)
        send(packet, note: "订阅新消息事件［\(NOTIF_VARIANTS[notifVariant])］")
    }

    func sendListing(offset: UInt16 = 0) {
        let n = wideFallback ? max(200, listingLimit) : listingLimit
        var body: [UInt8] = []
        body += lenHeader(HDR_TYPE, Array(LISTING_TYPE.utf8))
        body += lenHeader(HDR_NAME, Array("inbox".utf8))
        // MaxListCount：只要最新的 N 条。服务端不认时下面会退回不带这个参数的写法。
        let limited = listingParamsSupported != false
        if limited {
            body += lenHeader(HDR_APPPARAMS, listingParameters(limit: n, offset: offset))
        }
        let note = limited ? "GET 收件箱列表（偏移 \(offset)，最多 \(n) 条）" : "GET 收件箱列表（不带条数限制）"
        send(frame(opcode: OBEX_GET_FINAL, body: withConnID(body)), note: note)
    }

    func sendContinue() {
        send(frame(opcode: OBEX_GET_FINAL, body: withConnID([])), note: "续传", resetAcc: false)
    }

    func sendMessageBody(handle: String) {
        let form = BODY_FORMS[bodyVariant]
        send(messageBodyRequest(form: form, handle: handle, connID: connectionID),
             note: "GET 正文［\(form.label)］")
    }

    // MARK: 接收

    func rfcommChannelData(_ ch: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        guard !stopped, phase != .idle, let cur = channel, ch === cur else { return }   // 旧通道上的残留数据，丢掉
        rxBuffer += Array(UnsafeRawBufferPointer(start: dataPointer, count: dataLength))

        while rxBuffer.count >= 3 {
            let len = Int(rxBuffer[1]) << 8 | Int(rxBuffer[2])
            guard len >= 3 else {
                emit("  ✗ 报文长度异常 \(len)，丢弃缓冲")
                rxBuffer.removeAll()
                return
            }
            guard rxBuffer.count >= len else { break }
            let packet = Array(rxBuffer[0..<len])
            rxBuffer.removeFirst(len)
            guard awaiting, !stopped, phase != .idle, ch === channel else { return }
            handle(packet)
        }
    }

    func handle(_ bytes: [UInt8]) {
        token += 1
        guard let op = bytes.first else { return }

        let isSuccess = (op & 0xF0) == 0xA0
        let isContinue = (op == 0x90)
        let headers = parseObexHeaders(bytes)

        for (id, value) in headers where id == HDR_CONNID {
            if connectionID == nil {
                connectionID = value
                emit("  已取得会话标识")
            }
        }
        for (id, value) in headers where id == HDR_BODY || id == HDR_END_OF_BODY {
            acc += value
        }

        if isContinue {
            chunks += 1
            if chunks <= (phase == .listing ? 512 : MAX_CHUNKS) {
                sendContinue()
                return
            }
            emit("  ✗ 分片超限")
            if phase == .listing { onPoll?(.incomplete) }
            scheduleReconnect()
            return
        }

        if !isSuccess {
            emit("  ✗ 响应码 0x\(String(format: "%02X", op))（\(bytes.count) 字节）")

            // 订阅被拒时换一种写法再试
            if phase == .subscribe && notifSupported == nil && notifVariant + 1 < NOTIF_VARIANTS.count {
                notifVariant += 1
                emit("  ↻ 换一种写法：\(NOTIF_VARIANTS[notifVariant])")
                sendNotifRegistration()
                return
            }
            if phase == .subscribe {
                notifSupported = false
                emit("  ⚠ 事件订阅未成功，本机继续用定时拉列表")
                phase = .setpath
                pathIndex = 0
                sendSetPath(FOLDER_PATH[pathIndex])
                return
            }

            // 手机不支持偏移时，仍然保留已成功读取的页。
            if phase == .listing && scan.offset > 0 {
                if wideFallback { finishScan(incomplete: true) }
                else { requestWiderPage() }
                return
            }
            // 列表请求带 AppParams 被拒时，退回整份列表
            if phase == .listing && listingParamsSupported != false && !listingTriedFallback {
                scan = InboxScan()
                listingParamsSupported = false
                listingTriedFallback = true
                emit("  ↻ 该请求形式被拒，改为不带条数限制")
                sendListing()
                return
            }

            // 取正文被拒：换一种写法重试同一个 handle；候选试完就退回列表里的摘要
            if phase == .body {
                if bodyVariant + 1 < BODY_FORMS.count {
                    bodyVariant += 1
                    emit("  ↻ 换一种写法：\(BODY_FORMS[bodyVariant].label)")
                    sendMessageBody(handle: bodyQueue[bodyIndex].handle)
                    return
                }
                messageBodySupported = false
                if bodyProbe {
                    emit("  ✗ \(BODY_FORMS.count) 种写法都被拒")
                    finish()
                    return
                }
                emit("  ⚠ \(BODY_FORMS.count) 种写法都被拒，本轮改用列表里的摘要")
                for i in bodyQueue.indices where bodyQueue[i].body.isEmpty { bodyQueue[i].body = bodyQueue[i].subject }
                deliverFresh()
                return
            }

            scheduleReconnect()
            return
        }

        awaiting = false

        switch phase {
        case .connect:
            onLinkChange?(true)
            emit("  ✓ 已连接手机")
            if listingParamsSupported == nil { listingParamsSupported = true }
            if mnsEnabled {
                phase = .subscribe
                notifVariant = 0
                sendNotifRegistration()
            } else {
                phase = .setpath
                pathIndex = 0
                sendSetPath(FOLDER_PATH[pathIndex])
            }

        case .subscribe:
            notifSupported = true
            emit("  ✓ 事件订阅成功［\(NOTIF_VARIANTS[notifVariant])］")
            phase = .setpath
            pathIndex = 0
            sendSetPath(FOLDER_PATH[pathIndex])

        case .setpath:
            pathIndex += 1
            if pathIndex < FOLDER_PATH.count {
                sendSetPath(FOLDER_PATH[pathIndex])
            } else {
                emit("  ✓ 已进入 收件箱")
                phase = .listing
                sendListing()
            }

        case .listing:
            finishListing()

        case .body:
            finishBody()

        case .idle:
            break
        }
    }

    // MARK: 一轮同步

    func finishListing() {
        let raw = String(decoding: acc, as: UTF8.self)
        let msgs = parseListing(raw)
        pollCount += 1

        if msgs.isEmpty && (bodyProbe || !isEmptyListing(raw)) {
            emit("  没有可解析的短信列表，保留现有同步状态")
            if scan.offset > 0 { finishScan(incomplete: true); return }
            scan = InboxScan()
            scheduleNextPoll(.invalidListing)
            return
        }

        // 正文探测：不比对已见，直接拿最新一条走一遍候选写法，跑完就退出
        if bodyProbe {
            guard let newest = msgs.max(by: { $0.datetime < $1.datetime }) else {
                emit("  [正文探测] 列表里没有可用的 handle")
                finish()
                return
            }
            emit("  [正文探测] 用最新一条")
            bodyQueue = [newest]
            bodyIndex = 0
            bodyVariant = 0
            bodyVariantConfirmed = false
            messageBodySupported = nil
            phase = .body
            sendMessageBody(handle: newest.handle)
            return
        }

        if store.state("bootstrap_at") == nil && store.count("seen_handle") == 0 {
            let saved = store.bootstrap(msgs)
            if !saved { emit("初始化未完成，将重试") }
            scheduleNextPoll(saved ? .success : .writeFailed)
            return
        }

        let limit = listingParamsSupported == false ? nil : Int(listingLimit)
        if wideFallback {
            let previous = scan.messages.count
            let step = scan.append(msgs, limit: max(200, Int(listingLimit)), store: store)
            let reachedBoundary = msgs.contains { store.isSeen($0.handle) }
            finishScan(incomplete: step != .complete || (!reachedBoundary && scan.messages.count == previous))
            return
        }
        switch scan.append(msgs, limit: limit, store: store) {
        case .more:
            sendListing(offset: UInt16(scan.offset))
        case .incomplete: requestWiderPage()
        case .complete: finishScan(incomplete: false)
        }
    }

    private func requestWiderPage() {
        wideFallback = true
        sendListing()
    }

    private func finishScan(incomplete: Bool) {
        if incomplete {
            emit("手机未继续分页，部分历史可能未补齐")
            incompleteScan = true
        }
        var fresh = scan.messages
        scan = InboxScan()
        wideFallback = false
        if fresh.isEmpty {
            emit("  无新短信")
            scheduleNextPoll()
            return
        }

        // 按时间正序处理，读起来跟手机上一致
        fresh.sort { $0.datetime < $1.datetime }
        beginBodyFetch(fresh)
    }

    // MARK: 逐条取回完整正文

    /// 列表里的摘要会被手机截短，长短信尤其明显。先按 handle 逐条取回正文，取完再通知入库。
    func beginBodyFetch(_ fresh: [Sms]) {
        bodyQueue = fresh
        bodyIndex = 0
        if messageBodySupported == false {
            for i in bodyQueue.indices where bodyQueue[i].body.isEmpty { bodyQueue[i].body = bodyQueue[i].subject }
            deliverFresh()
            return
        }
        phase = .body
        sendNextBody()
    }

    func sendNextBody() {
        guard bodyIndex < bodyQueue.count else {
            deliverFresh()
            return
        }
        sendMessageBody(handle: bodyQueue[bodyIndex].handle)
    }

    func finishBody() {
        let text = cleanMessageBody(acc)
        if !text.isEmpty { bodyQueue[bodyIndex].body = text }
        if !bodyVariantConfirmed {
            bodyVariantConfirmed = true
            emit("      ✓ 取正文成功［\(BODY_FORMS[bodyVariant].label)］")
        }
        emit("      ✓ 正文 \(text.count) 字")
        bodyIndex += 1
        sendNextBody()
    }

    /// 通知并入库。正文没取到时用列表里的摘要兜底。
    func deliverFresh() {
        let fresh = bodyQueue
        bodyQueue = []
        bodyIndex = 0
        phase = .listing

        if bodyProbe {
            emit("")
            emit("  [正文探测] 结果")
            for m in fresh {
                emit("    正文 \(m.body.count) 字")
            }
            emit("  ✓ 可用写法［\(BODY_FORMS[bodyVariant].label)］")
            finish()
            return
        }

        let saved = store.deliver(fresh, preview: preview) { title, subtitle, body, completion in
            Notifier.shared.post(title: title, subtitle: subtitle, body: body, completion: completion)
        }
        scheduleNextPoll(saved ? .success : .writeFailed)
    }

    func scheduleNextPoll(_ result: PollResult = .success) {
        pendingPoll?.cancel()
        pendingPoll = nil
        awaiting = false
        let outcome: PollResult = incompleteScan && result == .success ? .incomplete : result
        incompleteScan = false
        if outcome == .success { retryStep = 0 }
        onPoll?(outcome)
        if once {
            emit("（--once：本轮结束，退出）")
            finish()
            return
        }
        phase = .listing
        var delay = pollInterval
        if immediatePollPending {
            immediatePollPending = false
            delay = 0.5
            emit("  事件曾在这一轮请求进行中到达，0.5 秒后补拉一次")
        } else {
            emit("  下次轮询 \(Int(pollInterval)) 秒后")
        }
        let attempt = connectAttempt
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped, attempt == self.connectAttempt,
                  !self.awaiting, self.phase == .listing else { return }
            self.pendingPoll = nil
            guard self.channel?.isOpen() == true else { self.scheduleReconnect(); return }
            self.sendListing()
        }
        pendingPoll = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // 唤醒与手动刷新可提前结束退避。事件订阅不能绕过重连节拍。
    func pollNow(resume: Bool = false) {
        guard !stopped, !once else { return }
        if phase == .idle {
            if resume { openSession() }
            return
        }
        guard let channel else { return }
        if phase != .connect && !channel.isOpen() {
            scheduleReconnect()
            if resume { openSession() }
            return
        }
        // 有请求在路上时先记下来，等它跑完立刻补一次，而不是丢掉这次事件
        guard !awaiting, phase == .listing else {
            immediatePollPending = true
            emit("  收到刷新请求，当前是 \(phase) 阶段，跑完立刻补一次")
            return
        }
        pendingPoll?.cancel()
        pendingPoll = nil
        emit("  立即刷新收件箱")
        phase = .listing
        sendListing()
    }

    // 心跳。轮询是静默的，卡住的时候光看日志分不出「在等」还是「已经不动了」。
    func heartbeat() {
        let link: String
        if channel == nil { link = "未开通道" }
        else if awaiting { link = "请求在途" }
        else { link = "通道已开" }
        let sub: String
        if !mnsEnabled { sub = "未启用" }
        else if notifSupported == nil { sub = "未试" }
        else { sub = notifSupported! ? "已接受" : "被拒" }
        emit("  · 心跳：\(link)，阶段 \(phase)，已轮询 \(pollCount) 次，事件订阅 \(sub)")
    }

    func finish() {
        if let ch = channel { _ = ch.close() }
        phase = .idle
        CFRunLoopStop(CFRunLoopGetCurrent())
    }
}
