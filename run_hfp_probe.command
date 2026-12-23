#!/bin/zsh
# 仅连接菜单栏中选定的手机，观察来电事件。
set -eu
cd "$(dirname "$0")"
tmpdir=$(mktemp -d)
trap 'rm -f "$tmpdir/hfp_probe"; rmdir "$tmpdir"' EXIT
echo "请先关闭菜单栏里的通话监听，避免与探针重复连接。"
echo "探针只观察来电，所有电话操作请在手机上完成。"
xcrun swiftc -O -framework IOBluetooth hfp_probe.swift -o "$tmpdir/hfp_probe"
"$tmpdir/hfp_probe"
