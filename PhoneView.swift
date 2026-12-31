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

struct PhoneView: View {
    @ObservedObject var monitor: CallMonitor
    let deviceName: String
    @State private var text = ""
    @State private var dial: DialRequest?
    @State private var clear = false

    private struct DialRequest: Identifiable {
        let id: UUID
        let number: String
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: HS.s3) {
                HStack {
                    Image(systemName: "phone.fill").foregroundStyle(Color.hsAccent)
                    Text(deviceName).font(.hsBodyStrong).lineLimit(1)
                    Spacer()
                    if monitor.control.phase == .active, let since = monitor.activeSince {
                        Text(since, style: .timer).monospacedDigit().fixedSize()
                            .foregroundStyle(Color.hsAccent)
                    }
                    Text(monitor.control.phase == .offline ? monitor.connection.rawValue : monitor.control.phase.rawValue).font(.hsCaption).foregroundStyle(Color.hsInk2)
                }
                switch monitor.control.phase {
                case .offline:
                    Text(monitor.detail).font(.hsBody).fixedSize(horizontal: false, vertical: true)
                    if monitor.connection.canRetry {
                        PanelButton(title: "重试通话连接", fillWidth: false) { monitor.retryNow() }
                    }
                case .idle: dialer
                case .blocked:
                    Text("通话状态不明确或有多路通话，请在手机上操作。").font(.hsBody)
                default:
                    if monitor.control.phase == .incoming {
                        Text(monitor.call.label).font(.hsSectionTitle)
                    }
                    PhoneActions(monitor: monitor)
                }
                Text(monitor.control.message.isEmpty
                     ? "音频由手机和系统管理，应用不主动切换。"
                     : monitor.control.message)
                    .font(.hsCaption).foregroundStyle(Color.hsInk3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20).background(Color.hsSurface)
            HairLine()
            HStack {
                Text("最近通话").font(.hsBodyStrong)
                Spacer()
                Button("清空记录") { clear = true }
                    .buttonStyle(.plain).font(.hsCaption).disabled(monitor.history.isEmpty)
                    .confirmationDialog("清空此设备在 Mac 上的通话记录？", isPresented: $clear) {
                        Button("清空", role: .destructive) { monitor.clearHistory() }
                        Button("取消", role: .cancel) {}
                    }
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            HairLine()
            if monitor.history.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "clock").font(.title)
                    Text("暂无通话记录").font(.hsBodyStrong)
                    Text("只记录开启监听后观察到的通话").font(.hsCaption)
                }.foregroundStyle(Color.hsInk3).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(monitor.history) { item in
                            HStack(spacing: 10) {
                                Text(item.direction).font(.hsBodyStrong)
                                Text(item.suffix.isEmpty ? "未知号码" : "尾号 " + item.suffix)
                                Spacer()
                                Text(item.result).foregroundStyle(Color.hsInk2)
                                Text(item.started, format: .dateTime.month().day().hour().minute())
                                    .monospacedDigit().foregroundStyle(Color.hsInk3)
                            }
                            .font(.hsCaption).padding(.horizontal, 20).padding(.vertical, 13)
                            HairLine()
                        }
                    }
                }
            }
        }
        .foregroundStyle(Color.hsInk)
        .frame(width: 420, height: 460)
        .background(Color.hsCanvas)
        .onChange(of: monitor.control.revision) { _, _ in
            text = ""
            dial = nil
            clear = false
        }
        .alert(item: $dial) { request in
            Alert(title: Text("使用 \(deviceName) 拨号？"),
                  message: Text(request.number),
                  primaryButton: .cancel(Text("取消")),
                  secondaryButton: .default(Text("确认拨出")) {
                      monitor.perform(.dial(request.number), revision: request.id)
                  })
        }
    }

    private var dialer: some View {
        let state = monitor.control
        let number = PhoneAction.number(text)
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                TextField("输入电话号码", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 17, design: .monospaced))
                    .disabled(state.pending)
                PanelButton(title: "拨号…", kind: .primary,
                            enabled: number != nil && !state.pending && !monitor.actionCoolingDown, fillWidth: false) {
                    if let number { dial = DialRequest(id: state.revision, number: number) }
                }
            }
            if !text.isEmpty && number == nil {
                Text("请输入 3 到 15 位数字，国际号码可用 + 开头。")
                    .font(.hsCaption).foregroundStyle(Color.hsDanger)
            }
        }
    }
}

final class PhoneWindowController {
    static let shared = PhoneWindowController()
    private var window: NSWindow?

    func show(monitor: CallMonitor, deviceName: String) {
        if let window, window.isVisible {
            window.makeKeyAndOrderFront(nil)
        } else {
            let view = PhoneView(monitor: monitor, deviceName: deviceName)
            let w = NSWindow(contentViewController: NSHostingController(rootView: view))
            w.title = "电话"
            w.styleMask.remove(.resizable)
            w.isReleasedWhenClosed = false
            w.center()
            window = w
            w.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func close() {
        window?.close()
        window = nil
    }
}
