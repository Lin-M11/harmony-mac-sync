#!/bin/zsh
# 仅连接菜单栏中已配对、已连接的手机。--check 只验证握手，默认等来电。
set -eu
cd "$(dirname "$0")"
tmpdir=$(mktemp -d)
trap 'rm -f "$tmpdir/hfp_probe"; rmdir "$tmpdir"' EXIT
echo "请先关闭菜单栏的来电提醒，短信可保持连接。请在手机上处理电话。"
xcrun swiftc -D HFP_ALERTS -D HFP_PROBE -lsqlite3 -parse-as-library \
    CallerID.swift HFPAlerts.swift SMSFeatures.swift SMSStorage.swift HarmonyCore.swift \
    CallControl.swift CallMonitor.swift PhoneView.swift DesignSystem.swift Tests/CheckIncoming.swift \
    -o "$tmpdir/hfp_probe"
if [[ "${1:-}" == --check ]]; then
    "$tmpdir/hfp_probe"
else
    "$tmpdir/hfp_probe" --wait
fi
