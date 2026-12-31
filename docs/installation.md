# 安装与升级 · Installation

[中文首页](../README.md) · [English](../README_EN.md) · [v1.2.1 预发布版](https://github.com/Lin-M11/harmony-mac-sync/releases/tag/v1.2.1)

## 下载前

以下下载步骤针对 v1.2.1 预发布版。当前开发分支的安装、两种构建和回退请看 [V1.5 使用说明](V1.5.md) 和 [V1.5.1 实验版](V1.5.1.md)，本地测试包最低要求 macOS 15.0。

v1.2.1 的 DMG 与 ZIP 均为 **Apple 芯片、macOS 15.0 或更高版本**。构建脚本中的 Info.plist 声明为 13.0，发布包实际可执行文件的最低版本是 15.0，请以实际二进制为准。没有提供 Intel 安装包。手机须支持蓝牙 MAP 才能同步短信，实验性来电提醒还需要 HFP。

The arm64 binary requires macOS 15 or later. Download either archive and the checksums from the same release. The app is ad hoc signed, without Apple notarization. If blocked, verify the download or build from trusted source. Do not disable system protections.

## 安装与校验

从同一预发布页下载一个安装包和 `SHA256SUMS.txt`。在下载目录中运行对应的一行，确认输出为 `OK`。校验值可用于检查下载内容是否完整。

```sh
grep 'arm64.dmg$' SHA256SUMS.txt | shasum -a 256 -c -
grep 'arm64.zip$' SHA256SUMS.txt | shasum -a 256 -c -
```

打开 DMG 或解压 ZIP，将 HarmonySync 拖到「应用程序」。当前采用本地临时签名，没有 Developer ID 签名和 Apple 公证。若 macOS 阻止启动，先核对来源和校验值，或按下方步骤从可信源码构建。不要全局关闭系统安全功能。

1. 在 Mac 蓝牙设置中完成手机配对，按手机提示确认服务访问。
2. 双击 HarmonySync，在菜单栏选手机并打开「短信监听」。允许蓝牙和通知。
3. 初次同步不导入历史短信。收到一条新短信后，检查菜单栏和「消息记录」。
4. 按需启用「通话监听」。待这一行显示「已连接 · 仅提醒」再测试来电。

## 从源码构建 · Build from source

需要 macOS、Xcode Command Line Tools 和 Swift。此次构建环境使用 Swift 6.1.2 和 macOS 15.5 SDK。下列命令构建指定版本，产物位于仓库根目录。

```sh
git clone --branch v1.2.1 https://github.com/Lin-M11/harmony-mac-sync.git
cd harmony-mac-sync
./build.sh
codesign --verify --strict HarmonySync.app
```

如需本地 DMG，另运行 `./package.sh`。脚本会清空并重建仓库的 `dist/` 目录，请先保留需要的旧文件。使用本机构建时，目标架构和最低系统版本可能随工具链变化。

## 数据、升级与回退

升级前退出应用与命令行同步进程，备份整个 `~/Library/Application Support/HarmonySync/` 文件夹。替换应用后打开一次，检查所选手机和短信监听。V1.4 暂停通话监听，回退到支持通话的版本时，旧版保存的通话开关可能触发 HFP 连接。

| 位置 | 内容 |
| --- | --- |
| `devices/<设备地址>.db` | 每台手机的短信、已见记录和同步状态 |
| `messages.db` | 保留的旧版数据库 |
| `devices/legacy-owner` | 旧库归属，无法确认时不会自动导入 |
| `sync.log` | 本次运行的同步日志 |

旧库仅在能确定升级前所选设备时复制。旧版如果混有多个设备的数据，无法自动拆分。回退时退出应用、备份当前数据，再打开旧版。新收到的短信不会自动写回旧库。不要通过 `--reset` 尝试迁移，该参数会清空目标设备的本地记录。

更多细节见[实现与回退方案](V1.1-V1.2.md)。
