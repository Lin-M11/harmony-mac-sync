# HarmonySync

[简体中文](README.md) · [v1.2.1 prerelease](https://github.com/Lin-M11/harmony-mac-sync/releases/tag/v1.2.1) · [Installation](docs/installation.md) · [Troubleshooting](docs/troubleshooting.md) · [Changelog](CHANGELOG.md)

Read incoming text messages from a HarmonyOS phone and copy verification codes from your Mac’s menu bar. HarmonySync connects directly over Bluetooth. You don’t need an account or a companion app on the phone.

![HarmonySync menu bar, sample SMS notification and incoming call banner](assets/banner.png)

> **Compatibility** · The prerelease targets Apple silicon and macOS 15 or later. SMS was tested on a Huawei Pura 80 Pro running HarmonyOS 7. **Call alerts are experimental** and still need testing on physical devices. Compatibility depends on the Bluetooth services your phone exposes.

## v1.5.2 test branch

[Call history](docs/V1.5.2.md) can display names from authorized Mac contacts. Older records can be linked manually. History stores a local contact identifier and the last four digits.

[Live call status, timing and missed-call filtering](docs/V1.5.1.md) are available in the experimental build. Durations are saved only for calls observed from answer through hang-up with history enabled.

[See the new interface and test checklist](docs/V1.5.md). The default build adds Mac-only unread flags, pinned senders and a ⇧⌘C shortcut for the latest matching code from the last five minutes. The gear opens settings. Sleep and wake preserve monitoring preferences.

Build with `HFP_ALERTS=1 ./package.sh` for experimental call alerts. Enable alerts manually after each launch. Contact matching and per-device history are optional. History keeps up to 50 entries with timestamps, results and up to four trailing digits. The app does not answer automatically or request audio transfers. Declining a call requires confirmation and still needs device testing. The downloads and screenshots below show v1.2.1.

## Get started

1. Download the [DMG](https://github.com/Lin-M11/harmony-mac-sync/releases/download/v1.2.1/HarmonySync-1.2.1-arm64.dmg) or [ZIP](https://github.com/Lin-M11/harmony-mac-sync/releases/download/v1.2.1/HarmonySync-1.2.1-arm64.zip) and drag HarmonySync to Applications. The build is ad hoc signed and has not been notarized by Apple. If macOS blocks it, see [verification and source builds](docs/installation.md).
2. Pair the phone in System Settings → Bluetooth. Open HarmonySync and allow Bluetooth and notifications when prompted.
3. Click the two speech bubbles in the menu bar, choose your phone and enable 短信监听 (SMS monitoring). The first connection marks existing messages as seen. **Send a new SMS to test it.**

## Using the app

| Menu bar | Message history |
| --- | --- |
| <img src="assets/screenshots/menubar.png" width="300" alt="Connection and monitoring switches"> | <img src="assets/screenshots/messages.png" width="510" alt="Search and copy verification codes"> |
| Check the last two messages. Control SMS monitoring, call alerts and launch at login independently. | Search by sender or text, filter by date and click 复制 to copy a code. |

| SMS notification | Incoming call · Experimental |
| --- | --- |
| <img src="assets/screenshots/notification.png" width="324" alt="Illustrative notification"> | <img src="assets/screenshots/incoming-call.png" width="324" alt="Dismissible call alert"> |
| The app tries to catch up after a disconnect. Batches over three messages get a single summary notification. Long messages may fall back to a preview. | The banner shows the last four digits when available. 忽略 dismisses it locally. Answer and end calls on the phone. |

Previews use fictional data. The SMS notification is an illustration. HarmonySync does not request audio transfers. Third-party push notifications, SMS replies, contacts and screen mirroring are currently unsupported.

**Disconnect or quit** · 断开 turns both monitors off. 退出 or ⌘Q in the panel quits the app and preserves your preferences.

## Privacy

Messages stay on your Mac in separate SQLite databases for each device. **The app does not encrypt the database.** Sync logs omit senders, message bodies and codes. Notifications, local history and the clipboard can still expose sensitive content. Never post personal data in public issues.

[Security](SECURITY.md) · [Architecture and tests](docs/architecture.md) · [Mirroring and control plan](docs/mac-control.md) · [Roadmap](docs/roadmap.md) · [Contributing](CONTRIBUTING.md) · [Report a problem](https://github.com/Lin-M11/harmony-mac-sync/issues/new/choose)
