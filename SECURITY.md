# 安全与隐私 · Security and privacy

**请勿公开敏感数据。** 请勿在 Issue、讨论、拉取请求或附件中粘贴真实短信、号码、验证码、蓝牙地址、完整日志、数据库、个人路径或可直接复现安全问题的细节。

## 报告安全问题

若仓库的 [Security 页面](https://github.com/Lin-M11/harmony-mac-sync/security) 提供 “Report a vulnerability”，请使用私密报告。若没有该入口，请仅在公开 Issue 中请求维护者提供私密联络方式，等待建立私密渠道后再发送详情。请提供受影响的版本、影响范围和最小化的模拟示例。

Do not post private data or vulnerability details in public issues. Use private reporting under Security if available. Otherwise, request a private contact channel without disclosing the issue.

## 本地数据

- [V1.5 测试版](docs/V1.5.md) 在每部手机的本机数据库中保留未读标记和置顶发件号码。来电记录需要单独开启，只保存最近 50 条记录的时间、方向、结果及可用尾号。联系人匹配需授权，姓名和完整来电号码不写入通话历史。关闭记录不会清空已有条目。
- 手动拒接可能影响真实通话，同时在其他设备接听有误挂断风险。诊断探针禁用拒接。

- [V1.4 测试版](docs/V1.4.md) 默认隐藏含验证提示词的短信正文，识别可能漏判。「全部隐藏」适用于菜单栏短信预览和新通知，消息记录仍显示原文。按钮复制的验证码仅写入本机，60 秒后检查版本再清理，不清理第三方剪贴板历史。

- V1.3 测试版在每台设备的数据库中保存最近 50 条本机通话记录，含时间、方向、结果与可用号码末四位。可在电话窗口清空。拨号确认会显示完整号码，请注意共享屏幕时的隐私。

- 短信数据库按蓝牙设备隔离，正文未做应用层加密。旧库、设备目录及系统备份都可能含有个人信息。
- 系统通知、消息记录和剪贴板可显示正文或验证码。使用共享屏幕前，请检查通知预览和剪贴板设置。
- 当前同步日志省略正文、验证码和发送者。旧版临时日志和自行保留的诊断文件可能含有敏感内容。
- 「退出」停止当前监听，保留偏好和本地记录。若不希望登录后恢复，请同时关闭「开机自启」和相应监听开关。

## 发布包

v1.2.1 为预发布版本，采用临时签名，未通过 Apple 公证。请从本仓库的 [Releases](https://github.com/Lin-M11/harmony-mac-sync/releases) 下载。校验与编译说明见[安装指南](docs/installation.md)。
