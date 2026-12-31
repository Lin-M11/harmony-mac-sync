import SwiftUI
import AppKit

/// 消息记录窗口的开合。
///
/// 关闭时释放查询和结果，避免后台刷新不可见窗口。
final class MessageWindowController: NSObject, NSWindowDelegate {
    static let shared = MessageWindowController()

    private var window: NSWindow?

    func windowWillClose(_ notification: Notification) {
        window = nil
    }

    func show() {
        if let w = window {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let host = NSHostingController(rootView: MessageWindowView().environmentObject(AppModel.shared))
        let w = NSWindow(contentViewController: host)
        w.title = "消息记录"
        w.setContentSize(NSSize(width: 560, height: 520))
        w.minSize = NSSize(width: 420, height: 360)
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.setFrameAutosaveName("HSMessageWindow")
        w.center()
        window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// 面板是系统托管的浮层，开完新窗口把它收掉，免得压在新窗口上面。
/// 只对浮层动手，认不出就什么也不做。
func dismissMenuBarPanel() {
    guard let w = NSApp.keyWindow, w is NSPanel else { return }
    w.orderOut(nil)
}

/// 消息记录窗口。未读和置顶仅在本机生效。
struct MessageWindowView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        // 同库行号在不同设备间可能重复。切换手机时销毁旧搜索、滚动位置和复制反馈。
        MessageList(sourceStore: model.store).id(model.chosenAddress)
    }
}

private struct MessageList: View {
    @EnvironmentObject private var model: AppModel
    let sourceStore: Store?
    @State private var keyword = ""
    @State private var unreadOnly = false
    @State private var sender: String?
    @State private var readThrough: Int64?
    @State private var copyFeedback: String?
    @State private var span: Span = .all
    @State private var codesOnly = false
    @State private var history = MessageHistory()
    @State private var days: [MessageHistory.Day] = []
    @State private var displayedFilter: MessageFilter?
    @State private var failed = false
    @State private var loading = true
    @State private var revision = 0
    @FocusState private var searchFocused: Bool

    private struct Request: Equatable {
        let source: MessageHistory.Source?
        let filter: MessageFilter
        let revision: Int
    }

    private var request: Request {
        let source = model.store.map { MessageHistory.Source(path: $0.path, count: model.totalCount) }
        let filter = MessageFilter(keyword: keyword, since: span.since, codesOnly: codesOnly,
                                   sender: sender, unread: unreadOnly ? model.inbox.unread : nil)
        return Request(source: source, filter: filter, revision: revision)
    }

    /// 时间范围筛选
    enum Span: String, CaseIterable, Identifiable {
        case all = "全部"
        case today = "今天"
        case week = "近 7 天"

        var id: String { rawValue }

        var since: Date? {
            let cal = Calendar.current
            let today = cal.startOfDay(for: Date())
            switch self {
            case .all: return nil
            case .today: return today
            case .week: return cal.date(byAdding: .day, value: -6, to: today)
            }
        }
    }

    var body: some View {
        let query = request
        VStack(spacing: 0) {
            header
            HairLine()
            if loading && days.isEmpty {
                ProgressView("正在读取消息…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if failed {
                VStack(spacing: HS.s3) {
                    Text("无法读取消息记录").font(.hsSectionTitle)
                    PanelButton(title: "重新读取", fillWidth: false) { revision += 1 }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if days.isEmpty {
                emptyState
            } else {
                list.id(displayedFilter)
            }
        }
        .frame(minWidth: 420, idealWidth: 560, maxWidth: 720,
               minHeight: 360, idealHeight: 520)
        .background(Color.hsCanvas)
        .task(id: query) { await reload(query) }
        .onChange(of: model.inbox.pins) { _, _ in
            if let sender, !model.inbox.pinned(sender) { self.sender = nil }
        }
        .alert("未能更新短信状态", isPresented: $model.inboxError) {
            Button("好", role: .cancel) {}
        } message: { Text("请检查数据库是否可用，再重试。") }
        .confirmationDialog("将这台手机在 Mac 上的全部短信标为已读？包括筛选外的短信。",
                            isPresented: Binding(get: { readThrough != nil }, set: { if !$0 { readThrough = nil } }),
                            titleVisibility: .visible, presenting: readThrough) { limit in
            Button("全部标为已读") { model.changeInbox(.readThrough(limit), in: sourceStore) }
            Button("取消", role: .cancel) {}
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            revision += 1
        }
    }

    // MARK: 头部

    private var header: some View {
        VStack(alignment: .leading, spacing: HS.s3) {
            HStack(spacing: HS.s2) {
                Text("消息记录")
                    .font(.hsWindowTitle)
                    .foregroundStyle(Color.hsInk)
                Spacer(minLength: HS.s2)
                Toggle("未读 \(model.inbox.unread.count)", isOn: $unreadOnly)
                    .toggleStyle(.checkbox).font(.hsCaption).tint(Color.hsAccent)
                    .help("只看在这台 Mac 上未读的短信")
                Toggle("只看验证码", isOn: $codesOnly)
                    .toggleStyle(.checkbox)
                    .font(.hsCaption)
                    .tint(Color.hsAccent)
                Button { readThrough = model.inbox.unread.max() } label: {
                    Image(systemName: "checkmark.circle").frame(width: 22, height: 22)
                }
                .disabled(model.inbox.unread.isEmpty)
                .buttonStyle(.plain)
                .help("全部标为已读").accessibilityLabel("全部标为已读")
            }

            HStack(spacing: HS.s3) {
                searchField
                HStack(spacing: HS.s1) {
                    ForEach(Span.allCases) { s in
                        spanChip(s)
                    }
                }
            }
            if !model.inbox.pins.isEmpty { pinnedSenders }
            HStack(spacing: HS.s2) {
                Text("共 \(days.reduce(0) { $0 + $1.messages.count }) 条")
                    .monospacedDigit().foregroundStyle(Color.hsInk3)
                Spacer()
                Button {
                    if let code = MessageHistory.latestCode(in: days, at: Date()) {
                        copyFeedback = CodeClipboard.shared.copy(code) ? "已复制" : "复制失败"
                    } else { copyFeedback = "近 5 分钟没有验证码" }
                } label: {
                    Label(copyFeedback ?? "复制最新验证码  ⇧⌘C", systemImage: "doc.on.doc")
                }
                .disabled(loading || displayedFilter != request.filter)
                .buttonStyle(.plain).foregroundStyle(Color.hsAccent)
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .help("仅复制当前结果中近 5 分钟的最新验证码，60 秒后自动清理")
                .task(id: copyFeedback) {
                    guard copyFeedback != nil else { return }
                    try? await Task.sleep(for: .seconds(2))
                    if !Task.isCancelled { copyFeedback = nil }
                }
            }.font(.hsCaption)
        }
        .padding(.horizontal, HS.s4)
        .padding(.top, HS.s5)
        .padding(.bottom, HS.s3)
        .background(Color.hsChrome)
    }

    private var pinnedSenders: some View {
        HStack(spacing: HS.s2) {
            Image(systemName: "pin.fill").foregroundStyle(Color.hsInk3)
                .accessibilityLabel("已置顶发件人")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: HS.s2) {
                    ForEach(model.inbox.pins) { item in
                        let active = sender == item.number
                        Button { sender = active ? nil : item.number } label: {
                            Text(item.name).lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: 136)
                                .foregroundStyle(active ? Color.hsOnAccent : Color.hsAccent)
                                .padding(.horizontal, 10).padding(.vertical, 4)
                                .background(active ? Color.hsAccent : Color.hsAccentSoft, in: Capsule())
                        }
                        .buttonStyle(.plain).help(item.number)
                        .accessibilityAddTraits(active ? .isSelected : [])
                        .contextMenu {
                            Button("取消置顶") { model.changeInbox(.pin(item.number, false), in: sourceStore) }
                        }
                    }
                }
            }.fixedSize(horizontal: false, vertical: true)
            if sender != nil { Button("全部发件人") { sender = nil }.buttonStyle(.plain) }
        }.font(.hsCaption)
    }

    private var searchField: some View {
        HStack(spacing: HS.s2) {
            Button { searchFocused = true } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.hsInk3)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("f", modifiers: .command)
            .accessibilityLabel("搜索短信")
            TextField("搜索发件人、号码或正文", text: $keyword)
                .focused($searchFocused)
                .help("用空格分隔多个关键词，按 ⌘F 搜索")
                .onExitCommand { keyword = ""; searchFocused = false }
                .textFieldStyle(.plain)
                .font(.hsBody)
                .foregroundStyle(Color.hsInk)
            if !keyword.isEmpty {
                Button {
                    keyword = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.hsInk3)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }
        }
        .padding(.horizontal, HS.s3)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: HS.rControl).fill(Color.hsCanvas))
        .overlay(
            RoundedRectangle(cornerRadius: HS.rControl)
                .strokeBorder(searchFocused ? Color.hsAccent : Color.hsLine, lineWidth: 1)
        )
        .frame(maxWidth: .infinity)
    }

    private func spanChip(_ s: Span) -> some View {
        let active = span == s
        return Button {
            span = s
        } label: {
            Text(s.rawValue)
                .font(.hsCaption)
                .foregroundStyle(active ? Color.hsAccent : Color.hsInk2)
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: HS.rControl)
                        .fill(active ? Color.hsAccentSoft : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: HS.rControl)
                        .strokeBorder(active ? Color.clear : Color.hsLine, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? [.isSelected] : [])
    }

    // MARK: 列表

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                ForEach(days) { g in
                    Section {
                        ForEach(g.messages) { m in
                            MessageRow(message: m, terms: displayedFilter?.terms ?? [],
                                       unread: model.inbox.unread.contains(m.id),
                                       pinned: model.inbox.pinned(m.peerNumber)) { action in
                                model.changeInbox(action, in: sourceStore)
                            }
                            HairLine()
                        }
                    } header: {
                        dayHeader(g.id)
                    }
                }
            }
        }
    }

    private func dayHeader(_ day: Date) -> some View {
        HStack(spacing: HS.s2) {
            Text(MessageList.dayLabel(day))
                .font(.hsSectionTitle)
                .foregroundStyle(Color.hsInk)
            Spacer(minLength: HS.s2)
        }
        .padding(.horizontal, HS.s4)
        .padding(.vertical, HS.s2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.hsChrome)
        .overlay(alignment: .bottom) { HairLine() }
    }

    private var emptyState: some View {
        VStack(spacing: HS.s3) {
            LinkMark(linked: false, color: .hsLineStrong, width: 96)
            Text(request.filter.active ? "没有匹配的短信" : "还没有短信")
                .font(.hsSectionTitle)
                .foregroundStyle(Color.hsInk)
            Text(request.filter.active
                 ? "试试减少关键词或放宽筛选条件。"
                 : "在菜单栏开启「短信监听」后，新收到的短信会显示在这里。")
                .font(.hsBody)
                .foregroundStyle(Color.hsInk3)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)
            if request.filter.active {
                PanelButton(title: "显示全部短信", fillWidth: false) {
                    keyword = ""
                    codesOnly = false
                    unreadOnly = false
                    sender = nil
                    span = .all
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(HS.s6)
    }

    // MARK: 数据

    @MainActor
    private func reload(_ query: Request) async {
        loading = true
        failed = false
        do {
            if !query.filter.terms.isEmpty { try await Task.sleep(for: .milliseconds(160)) }
            let result: [MessageHistory.Day]
            if let source = query.source {
                result = try await history.search(source, filter: query.filter)
            } else if model.needsSetup {
                result = []
            } else {
                throw CocoaError(.fileReadUnknown)
            }
            try Task.checkCancellation()
            displayedFilter = query.filter
            days = result
        } catch {
            guard !Task.isCancelled else { return }
            days = []
            failed = true
        }
        loading = false
    }

    static func dayLabel(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return "今天" }
        if cal.isDateInYesterday(d) { return "昨天" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = cal.isDate(d, equalTo: Date(), toGranularity: .year) ? "M月d日 EEEE" : "yyyy年M月d日"
        return f.string(from: d)
    }
}

// MARK: - 行

/// 列表行：左边发件人固定 108px，中间正文，右边时间。
struct MessageRow: View {
    let message: StoredMessage
    let terms: [String]
    let unread: Bool
    let pinned: Bool
    let change: (Store.InboxAction) -> Void

    private var readTitle: String { unread ? "标为已读" : "标为未读" }
    private var pinTitle: String { pinned ? "取消置顶" : "置顶发件人" }
    private var canPin: Bool { !message.peerNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func highlighted(_ text: String) -> Text {
        guard !terms.isEmpty else { return Text(text) }
        var result = AttributedString(text)
        for term in terms {
            var start = result.startIndex
            while let match = result[start...].range(of: term, options: [.caseInsensitive, .widthInsensitive]) {
                guard match.upperBound > start else { break }
                result[match].backgroundColor = Color.hsAccentSoft
                result[match].foregroundColor = Color.hsAccent
                start = match.upperBound
            }
        }
        return Text(result)
    }

    @State private var hovered = false

    var body: some View {
        HStack(alignment: .top, spacing: HS.s3) {
            VStack(alignment: .leading, spacing: 1) {
                highlighted(message.displayName.isEmpty ? "未知发件人" : message.displayName)
                    .font(.hsBodyStrong)
                    .foregroundStyle(Color.hsInk)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !message.peerName.isEmpty, !message.peerNumber.isEmpty {
                    highlighted(message.peerNumber)
                        .font(.hsCaption)
                        .monospacedDigit()
                        .foregroundStyle(Color.hsInk3)
                        .lineLimit(1)
                }
                HStack(spacing: HS.s2) {
                    Button { change(.unread(message.id, !unread)) } label: {
                        Image(systemName: unread ? "envelope.badge.fill" : "envelope.open")
                            .frame(width: 22, height: 22)
                            .foregroundStyle(unread ? Color.hsAccent : Color.hsInk3)
                    }.help(readTitle).accessibilityLabel(readTitle)
                    if canPin {
                        Button { change(.pin(message.peerNumber, !pinned)) } label: {
                            Image(systemName: pinned ? "pin.fill" : "pin")
                                .frame(width: 22, height: 22)
                                .foregroundStyle(pinned ? Color.hsAccent : Color.hsInk3)
                        }.help(pinTitle).accessibilityLabel(pinTitle)
                    }
                }.buttonStyle(.plain).font(.hsCaption)
            }
            .frame(width: 108, alignment: .leading)

            VStack(alignment: .leading, spacing: HS.s2) {
                highlighted(message.body)
                    .font(.hsBody)
                    .foregroundStyle(Color.hsInk2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let code = message.verificationCode {
                    CopyChip(code: code)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(MessageRow.clock(message.sentAt))
                .font(.hsCaption)
                .monospacedDigit()
                .foregroundStyle(Color.hsInk3)
        }
        .padding(.horizontal, HS.s4)
        .padding(.vertical, HS.s3)
        .background(hovered ? Color.hsHover : Color.clear)
        .overlay(alignment: .leading) {
            if unread { Rectangle().fill(Color.hsAccent).frame(width: 3) }
        }
        .onHover { hovered = $0 }
        .contextMenu {
            Button(readTitle) { change(.unread(message.id, !unread)) }
            if canPin { Button(pinTitle) { change(.pin(message.peerNumber, !pinned)) } }
        }
    }

    static func clock(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: d)
    }
}

/// 两处入口使用同一个剪贴板所有者，关闭窗口不会撤销计时器。
struct CopyChip: View {
    let code: String
    var compact = false
    @State private var feedback: String?
    @State private var feedbackID = 0

    var body: some View {
        Button {
            feedback = CodeClipboard.shared.copy(code) ? "已复制" : "复制失败"
            feedbackID += 1
        } label: {
            HStack(spacing: HS.s1) {
                if !compact { Text(code).font(.hsMono) }
                Image(systemName: feedback == "已复制" ? "checkmark" : "doc.on.doc")
                Text(feedback ?? (compact ? "复制验证码" : "复制"))
            }
            .font(.hsCaption)
            .foregroundStyle(Color.hsAccent)
            .padding(.horizontal, HS.s2)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: HS.rControl).fill(Color.hsAccentSoft))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel(feedback ?? "复制验证码")
        .help("仅复制到本机，60 秒后清理，不影响后来复制的内容")
        .task(id: feedbackID) {
            guard feedback != nil else { return }
            try? await Task.sleep(for: .milliseconds(1500))
            if !Task.isCancelled { feedback = nil }
        }
        .onDisappear { feedback = nil }
    }
}
