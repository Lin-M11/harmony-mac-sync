import AppKit
import IOBluetooth

/// 复用实验包的通道选择、协商和浮窗。仅输出连接阶段，不读取短信或记录号码。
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
        monitor.changed = { state in
            print(state.rawValue)
            if wait && state == .listening { print("可拨入测试，等待约 3 分钟。请在手机端处理。") }
        }
        monitor.start(device)
        let deadline = Date().addingTimeInterval(wait ? 180 : 18)
        var ringing = false
        var success = false
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            if monitor.connection.canRetry { break }
            if monitor.connection != .listening { continue }
            if !wait { success = true; break }
            if monitor.call.ringing && !ringing {
                ringing = true
                print("收到来电状态。")
            }
            if ringing && !monitor.call.ringing {
                print("来电提醒已结束。")
                success = true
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
