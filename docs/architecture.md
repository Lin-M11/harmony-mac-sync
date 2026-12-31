# 架构与自检

[返回首页](../README.md) · [版本实施与真机验收](V1.1-V1.2.md) · [协议实验记录](../鸿蒙7-Mac消息同步-技术方案.md)

```mermaid
flowchart LR
    Phone[鸿蒙手机] -->|MAP 事件| MNS[Mac 事件监听]
    MNS --> Pull[拉取列表与正文]
    Timer[轮询与唤醒] --> Pull
    Pull <-->|OBEX / RFCOMM| Phone
    Pull --> DB[(按设备分库)]
    DB --> Notify[系统通知]
    DB --> Window[消息记录]
    Phone -.->|HFP 信令| Call[实验版来电浮窗]
    Call -.->|用户开启记录| DB
    Window -->|本机未读与置顶| DB
```

## 源码入口

| 模块 | 入口与职责 |
| --- | --- |
| 生命周期 | [HarmonyApp.swift](../HarmonyApp.swift) 与 [AppModel.swift](../AppModel.swift) 管理菜单栏、设备选择和独立开关。 |
| 短信 | [HarmonyCore.swift](../HarmonyCore.swift) 处理 MAP、MNS、断线重连、正文和系统通知。[SMSStorage.swift](../SMSStorage.swift) 负责设备分库、分页、事务与通知回写。 |
| 短信交互 | [SMSFeatures.swift](../SMSFeatures.swift) 负责验证码、预览脱敏、剪贴板和后台搜索。 |
| 来电实验版 | [HFPAlerts.swift](../HFPAlerts.swift) 选择 RFCOMM 通道并处理指示器。[CallerID.swift](../CallerID.swift) 匹配号码和复核拒接请求。[CallMonitor.swift](../CallMonitor.swift) 处理提醒和状态变化。[本机记录](../CallControl.swift) 在[来电窗口](../PhoneView.swift)中按尾号或结果筛选。 |
| 界面 | [菜单栏](../PanelView.swift)、[历史窗口](../MessageWindowView.swift)、[组件](../DesignSystem.swift) 和 [设计规范](../DESIGN.md)。 |
| 诊断 | [命令行入口](../HarmonyCLI.swift)、[来电探针](../Tests/CheckIncoming.swift)、[离线回归](../Tests/Regression.swift)。 |

设备配对由操作系统管理。蓝牙地址用于选择设备，OBEX Connection ID 用于关联会话，内部 token 计数器用于丢弃过期的超时回调。短信验证码只用于展示与手动复制。

## 本地验证

在仓库根目录运行回归测试。其余命令需先执行 [构建](installation.md)。

```sh
./Tests/run.sh
./HarmonyCLI.bin --dump-notif
./HarmonyCLI.bin --dump-msg
./HarmonyCLI.bin --mns-selftest
```

使用本地模拟数据可测试列表、验证码和正文解析。

```sh
./HarmonyCLI.bin --parse listing.xml
./HarmonyCLI.bin --codes codes.txt
./HarmonyCLI.bin --body raw.txt
```

## 真机验证

先退出菜单栏应用，避免两个进程争用同一部手机。CLI 默认读取之前选择的设备。以下命令按需单独运行。同步会写入真实本地数据库。

```sh
./HarmonyCLI.bin --once
./HarmonyCLI.bin --interval 2
./HarmonyCLI.bin --body-probe
./run_hfp_probe.command
```

`run_notify_check.command` 会发送一条测试通知。`run_sync.command` 和 `run_fast_sync.command` 会运行同步。诊断结果提交前请按[隐私说明](../SECURITY.md)脱敏。
