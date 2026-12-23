#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."
temp=$(mktemp -d)
trap 'rm -f "$temp/regression"; rmdir "$temp"' EXIT
xcrun swiftc -D REGRESSION -parse-as-library -lsqlite3 \
    HarmonyCore.swift SMSStorage.swift CallMonitor.swift DesignSystem.swift Tests/Regression.swift \
    -o "$temp/regression"
"$temp/regression"
if grep -En '\.(acceptCall|acceptCallOnPhone|endCall|connectSCO|transferAudioToComputer|transferAudioToPhone)\(' CallMonitor.swift AppModel.swift HarmonyCore.swift HarmonyApp.swift hfp_probe.swift; then
    echo '来电监听不得操作电话或音频'
    exit 1
fi
