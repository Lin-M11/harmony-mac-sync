import AppKit
import IOBluetooth

/// 复用实验包的通道选择、协商和浮窗。只在内存验证记录分类，不读取短信、通讯录或输出号码。
#if !HFP_PROBE || !HFP_ALERTS
#error("来电诊断必须同时启用 HFP_PROBE 与 HFP_ALERTS")
#endif
@main struct CheckIncoming {
    @MainActor static func main() {
        setvbuf(stdout, nil, _IONBF, 0)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        guard let address = UserDefaults(suiteName: "com.linlu.harmonysync")?.string(forKey: "deviceAddress"),
              let device = IOBluetoothDevice(addressString: address), device.isPaired(), device.isConnected() else {
            print("请先在 HarmonySync 中选择手机并确认短信连接正常。")
            exit(1)
        }
        guard let channel = HFPService.channel(for: device) else {
            print("未找到可验证的免提网关通道。")
            exit(1)
        }
        print("SDP 免提网关通道 \(channel)")
        let monitor = CallMonitor()
        let wait = CommandLine.arguments.contains("--wait")
        guard let scratch = Store(path: ":memory:") else { exit(1) }
        defer { withExtendedLifetime(scratch) {} }
        monitor.useStore(scratch)
        monitor.setKeepHistory(wait)
        monitor.changed = { state in
            print(state.rawValue)
            if wait && state == .listening { print("可拨入测试，等待约 3 分钟。请在手机端处理。") }
        }
        monitor.start(device)
        var deadline = Date().addingTimeInterval(wait ? 180 : 18)
        var ringing = false
        var success = false
        var ended = false
        var displayed = false
        var answered = false
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            if monitor.connection.canRetry { break }
            if monitor.connection != .listening { continue }
            if !wait { success = true; break }
            if monitor.call.ringing && !ringing {
                ringing = true
                deadline = Date().addingTimeInterval(80)
                print("收到来电状态。")
            }
            if !displayed && monitor.call.visible && monitor.call.label.hasPrefix("尾号 ") {
                displayed = true
                print("检测到来电尾号，未输出号码。")
            }
            if ringing && !monitor.call.ringing && !ended {
                ended = true
                deadline = Date().addingTimeInterval(3)
                print("来电提醒已结束。")
            }
            if ended && monitor.isTalking {
                if !answered {
                    answered = true
                    deadline = Date().addingTimeInterval(60)
                    print("已接通，等待手机挂断。")
                }
                continue
            }
            if ended, let result = monitor.history.first?.outcome {
                print("内存记录结果为「\(result.rawValue)」，共 \(monitor.history.count) 条。")
                success = monitor.history.count == 1 && [.missed, .answered].contains(result)
                if result == .answered {
                    let timed = monitor.history.first?.talkSeconds != nil
                    print(timed ? "已确认通话时长。" : "未确认通话时长。")
                    success = success && timed
                }
                break
            }
        }
        monitor.stop()
        if !success {
            print("未完成验证。")
            exit(2)
        }
    }
}
