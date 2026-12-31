import SwiftUI
import AppKit

/// 菜单栏应用。
///
/// 不占 Dock：Info.plist 里 `LSUIElement` 为真，启动时再把激活策略设成 accessory，
/// 两道都做，免得某一种启动路径下漏出 Dock 图标。
@main
struct HarmonySyncApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared

    init() {
        // 独立通知自检不能激活用户保存的短信或电话监听。
        if CommandLine.arguments.contains("--test-notify") {
            let notifier = Notifier.shared
            notifier.prepare(activate: true)
            notifier.waitForAuthorization(seconds: 45)
            notifier.reportSettings()
            var result: Bool?
            notifier.post(title: "通知自检", subtitle: "", body: "HarmonySync 测试通知") { result = $0 }
            let deadline = Date().addingTimeInterval(5)
            while result == nil && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            }
            emit(result == true ? "测试通知已提交" : "测试通知未提交")
            exit(result == true ? 0 : 1)
        }
    }

    var body: some Scene {
        MenuBarExtra {
            PanelView().environmentObject(model)
        } label: {
            Image(nsImage: model.menuBarImage)
                .accessibilityLabel("鸿蒙短信同步")
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // 通知身份：先问一次授权，之后新短信就能以 App 的名义弹出来
        Notifier.shared.prepare()
        _ = AppModel.shared
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(sleeping), name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(clearCode), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
    }

    @objc private func sleeping() {
        AppModel.shared.prepareForSleep()
    }

    @objc private func clearCode() {
        CodeClipboard.shared.clearIfOwned()
    }

    @objc private func wake() {
        AppModel.shared.resumeAfterWake()
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        AppModel.shared.shutdown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
