import AppKit
import SwiftUI

/// 闭包捕获展示时的版本，不能在点击时取新版本替代。
struct PhoneActions: View {
    @ObservedObject var monitor: CallMonitor
    var banner = false

    var body: some View {
        let state = monitor.control
        HStack(spacing: HS.s2) {
            if banner {
                PanelButton(title: "忽略", fillWidth: false) { monitor.ignore(revision: state.revision) }
                    .help("只收起 Mac 提醒，不影响手机响铃")
            }
            if banner, let ticket = monitor.callerTicket {
                let confirming = monitor.confirming
                Button(confirming ? "确认拒接" : "拒接…") {
                    monitor.decline(ticket, confirmed: confirming)
                }
                .buttonStyle(.bordered)
                .tint(Color.hsDanger)
                .help("再次确认会在手机上拒接。已在手机上操作时请勿点击。")
            }
            #if !HFP_ALERTS
            if state.phase == .incoming {
                PanelButton(title: "拒接", enabled: !state.pending) {
                    monitor.perform(.decline, revision: state.revision)
                }
                PanelButton(title: "接听", kind: .primary, enabled: !state.pending) {
                    monitor.perform(.answer, revision: state.revision)
                }
            } else if !banner && (state.phase == .active || state.phase == .outgoing) {
                Button {
                    monitor.perform(.hangUp, revision: state.revision)
                } label: {
                    Label("挂断", systemImage: "phone.down.fill")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .tint(Color.hsDanger)
                .disabled(state.pending)
            }
            #endif
        }
        .disabled(monitor.actionCoolingDown)
    }
}

struct RingBanner: View {
    @ObservedObject var monitor: CallMonitor

    var body: some View {
        VStack(spacing: HS.s3) {
            HStack(spacing: HS.s3) {
                Image(systemName: "phone.fill")
                    .foregroundStyle(Color.hsAccent)
                    .frame(width: 40, height: 40)
                    .background(Color.hsAccentSoft, in: Circle())
                VStack(alignment: .leading, spacing: 3) {
                    Text(monitor.callerName ?? monitor.call.label).font(.hsSectionTitle).foregroundStyle(Color.hsInk).lineLimit(1)
                    Text(monitor.confirming ? "再次点击将在手机上拒接" : monitor.control.message.isEmpty
                         ? (monitor.control.phase == .incoming ? "手机来电" : "请在手机上处理")
                         : monitor.control.message)
                        .font(.hsCaption).foregroundStyle(Color.hsInk2)
                }
                Spacer()
            }
            PhoneActions(monitor: monitor, banner: true)
        }
        .padding(16)
        .frame(width: 338, height: 126)
        .background(Color.hsSurface, in: RoundedRectangle(cornerRadius: 16))
    }
}

/// 来电历史和提醒分开控制。这里仅管理本机记录，不能向手机发送电话操作。
struct PhoneView: View {
    @ObservedObject var monitor: CallMonitor
    let deviceName: String
    @State private var keyword = ""
    @State private var clear = false
    @FocusState private var searching: Bool

    var body: some View {
        let items = monitor.history.filter { $0.matches(keyword) }
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: HS.s3) {
                HStack {
                    Text("来电记录").font(.hsWindowTitle)
                    Spacer()
                    Text(monitor.connection.rawValue).font(.hsCaption)
                        .foregroundStyle(monitor.connection == .listening ? Color.hsAccent : Color.hsInk3)
                }
                HStack(spacing: HS.s2) {
                    Image(systemName: "iphone").foregroundStyle(Color.hsAccent)
                    Text(deviceName).font(.hsBodyStrong).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text("保留记录").font(.hsCaption).fixedSize()
                    HSSwitch(isOn: Binding(get: { monitor.keepHistory }, set: monitor.setKeepHistory))
                        .accessibilityLabel("保留记录")
                }
                Text("仅在开启来电提醒和记录后，保存此手机最近 50 条来电的时间、尾号和结果。关闭记录后保留已有条目。")
                    .font(.hsCaption).foregroundStyle(Color.hsInk3)
                    .fixedSize(horizontal: false, vertical: true)
                if !monitor.historyError.isEmpty {
                    Text(monitor.historyError).font(.hsCaption).foregroundStyle(Color.hsDanger)
                }
                if monitor.connection.canRetry {
                    HStack {
                        Text(monitor.detail).font(.hsCaption).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        PanelButton(title: "重试", fillWidth: false) { monitor.retryNow() }
                    }
                }
                HStack(spacing: HS.s2) {
                    Button { searching = true } label: { Image(systemName: "magnifyingglass") }
                        .buttonStyle(.plain).accessibilityLabel("搜索来电")
                        .keyboardShortcut("f", modifiers: .command)
                    TextField("搜索尾号或结果，如 1234 未接", text: $keyword)
                        .textFieldStyle(.plain).focused($searching)
                        .onExitCommand { keyword = ""; searching = false }
                    if !keyword.isEmpty {
                        Button { keyword = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).accessibilityLabel("清空搜索")
                    }
                }
                .padding(.horizontal, HS.s3).padding(.vertical, 6)
                .background(Color.hsCanvas, in: RoundedRectangle(cornerRadius: HS.rControl))
                .overlay(RoundedRectangle(cornerRadius: HS.rControl)
                    .strokeBorder(searching ? Color.hsAccent : Color.hsLine))
            }
            .padding(HS.s4).background(Color.hsChrome)
            HairLine()
            if items.isEmpty {
                VStack(spacing: HS.s2) {
                    Image(systemName: "phone.arrow.down.left").font(.title)
                    Text(keyword.isEmpty ? "暂无通话记录" : "没有匹配的记录").font(.hsBodyStrong)
                    if keyword.isEmpty && !monitor.keepHistory {
                        Text("打开「保留记录」后，从下一通来电开始记录。").font(.hsCaption)
                    }
                }.foregroundStyle(Color.hsInk3).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { item in
                            HStack(spacing: HS.s2) {
                                Text(item.direction).font(.hsCaption).foregroundStyle(Color.hsInk3)
                                Text(item.suffix.isEmpty ? "未知号码" : "尾号 " + item.suffix)
                                    .font(.hsBodyStrong).monospacedDigit()
                                Spacer()
                                Text(item.result)
                                    .foregroundStyle(item.outcome == .missed ? Color.hsDanger : Color.hsInk2)
                                Text(item.started, format: .dateTime.month().day().hour().minute())
                                    .monospacedDigit().foregroundStyle(Color.hsInk3)
                            }
                            .font(.hsCaption).padding(.horizontal, HS.s4).padding(.vertical, HS.s3)
                            HairLine()
                        }
                    }
                }
            }
            HairLine()
            HStack {
                Text("共 \(items.count) 条").foregroundStyle(Color.hsInk3).monospacedDigit()
                Spacer()
                Button("清空全部记录…") { clear = true }
                    .buttonStyle(.plain).disabled(monitor.history.isEmpty)
                    .confirmationDialog("清空这台手机在 Mac 上的全部通话记录？包括搜索结果以外的记录。",
                                        isPresented: $clear, titleVisibility: .visible) {
                        Button("清空全部记录", role: .destructive) { monitor.clearHistory() }
                        Button("取消", role: .cancel) {}
                    }
            }.font(.hsCaption).padding(HS.s4)
        }
        .foregroundStyle(Color.hsInk)
        .frame(minWidth: 440, idealWidth: 480, minHeight: 380, idealHeight: 480)
        .background(Color.hsCanvas)
    }
}

final class PhoneWindowController: NSObject, NSWindowDelegate {
    static let shared = PhoneWindowController()
    private var window: NSWindow?

    func show(monitor: CallMonitor, deviceName: String) {
        if let window, window.isVisible {
            window.makeKeyAndOrderFront(nil)
        } else {
            let view = PhoneView(monitor: monitor, deviceName: deviceName)
            let w = NSWindow(contentViewController: NSHostingController(rootView: view))
            w.title = "来电记录"
            w.setContentSize(NSSize(width: 480, height: 480))
            w.minSize = NSSize(width: 440, height: 410)
            w.delegate = self
            w.isReleasedWhenClosed = false
            w.center()
            window = w
            w.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
    }

    func close() {
        window?.close()
        window = nil
    }
}
