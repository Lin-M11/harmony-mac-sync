# HarmonySync

[English](README_EN.md) · [下载 v1.2.1 预发布版](https://github.com/Lin-M11/harmony-mac-sync/releases/tag/v1.2.1) · [安装指南](docs/installation.md) · [常见问题](docs/troubleshooting.md) · [更新记录](CHANGELOG.md)

写代码、开会时，手机可以留在包里。HarmonySync 通过蓝牙把鸿蒙手机的新短信送到 Mac，在菜单栏里就能查消息、复制验证码。手机端不用装应用，也无需注册账号。

![HarmonySync 菜单栏、短信通知和来电提醒示意](assets/banner.png)

> **兼容性**　预发布包适用于搭载 Apple 芯片的 Mac，最低系统版本为 macOS 15。短信功能已在华为 Pura 80 Pro（HarmonyOS 7）上验证。**来电提醒仍在实验阶段**，需要更多真机测试。其他机型的支持情况取决于手机开放的蓝牙服务。

## V1.5.2 测试分支

[来电记录姓名与旧记录关联](docs/V1.5.2.md) · 新来电按完整号码匹配唯一联系人。旧记录可手动关联。

[新版来电状态、计时和未接筛选](docs/V1.5.1.md) · [V1.5 短信操作与设置](docs/V1.5.md)

- **短信**　支持本机未读、置顶发件人和组合搜索。在消息记录中按 ⇧⌘C 复制当前结果中近 5 分钟的最新验证码。右上角齿轮可设置预览、开机自启和手机。
- **来电实验版**　使用 `HFP_ALERTS=1 ./package.sh` 构建。每次启动后手动开启来电提醒。可选匹配本机联系人，按手机独立开启来电记录，最多保留 50 条，可筛选未接、搜索尾号，并查看已接通来电的时长。拒接需二次确认，仍待真机验证。不会自动接听或主动切换音频。
- **连接**　休眠后恢复原来开启的监听。已完成离线回归和部分真机测试，详见[验收记录](docs/V1.5.1.md#验证范围)。默认 `./package.sh` 仍只构建短信功能。

下方下载和日常使用截图对应已发布的 V1.2.1。

## 开始使用

1. 下载 [DMG 安装包](https://github.com/Lin-M11/harmony-mac-sync/releases/download/v1.2.1/HarmonySync-1.2.1-arm64.dmg) 或 [ZIP 压缩包](https://github.com/Lin-M11/harmony-mac-sync/releases/download/v1.2.1/HarmonySync-1.2.1-arm64.zip)，将 HarmonySync 拖入「应用程序」。当前使用本地临时签名，未经 Apple 公证。若系统阻止打开，请先阅读[校验与源码构建指南](docs/installation.md)。
2. 在 Mac 的「系统设置 → 蓝牙」里与手机配对。打开 HarmonySync，按提示允许蓝牙和通知。
3. 点击菜单栏里的双气泡图标，选择手机，开启「短信监听」。首次连接只记录已存在的短信标识，**请用一条新短信测试**。

## 日常使用

| 菜单栏 | 消息记录 |
| --- | --- |
| <img src="assets/screenshots/menubar.png" width="300" alt="手机连接状态、监听开关及最近两条短信"> | <img src="assets/screenshots/messages.png" width="510" alt="搜索短信、按时间筛选并复制验证码"> |
| 查看最近两条短信，分别控制短信、通话监听和开机自启。 | 搜索发件人或正文，按今天或近七天筛选。点验证码旁的「复制」即可使用。 |

| 短信通知 | 来电提醒 · 实验性 |
| --- | --- |
| <img src="assets/screenshots/notification.png" width="324" alt="示例短信通知"> | <img src="assets/screenshots/incoming-call.png" width="324" alt="来电尾号和忽略按钮"> |
| 离线后自动尝试补拉，同批超过三条时合并为一条提醒。完整正文取不到时使用摘要。 | 收到号码时仅显示末四位。「忽略」只关闭 Mac 提醒，接听和挂断都在手机上操作。 |

以上预览使用虚构数据，短信通知为示意图。应用不会主动切换通话音频。当前不支持微信等应用推送、短信回复、联系人同步或手机镜像。

**断开与退出**　「断开」关闭两个监听开关，应用继续运行。「退出」或面板中的 ⌘Q 会退出应用，下次启动恢复原设置。

## 数据与隐私

- 短信通过蓝牙直连传输，保存在 Mac 本地。每部手机使用独立的 SQLite 数据库，**正文未做应用层加密**。
- 同步日志不记录短信正文、验证码和发送者。通知预览、消息记录与复制后的系统剪贴板仍可能显示敏感信息。
- [数据位置与升级回退](docs/installation.md) · [安全反馈与隐私注意事项](SECURITY.md)

## 开发与反馈

[从源码构建](docs/installation.md) · [架构与自检命令](docs/architecture.md) · [投屏与控制方案](docs/mac-control.md) · [路线图](docs/roadmap.md) · [贡献指南](CONTRIBUTING.md) · [提交反馈](https://github.com/Lin-M11/harmony-mac-sync/issues/new/choose)

欢迎反馈不同机型的兼容性。请只提供系统版本、机型、复现步骤和脱敏后的结果。
