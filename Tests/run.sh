#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."
temp=$(mktemp -d)
trap 'rm -f "$temp/regression"; rmdir "$temp"' EXIT
xcrun swiftc -D REGRESSION -D HFP_ALERTS -parse-as-library -lsqlite3 \
    AppModel.swift CallerID.swift HFPAlerts.swift Tests/HFPTests.swift HarmonyCore.swift SMSFeatures.swift SMSStorage.swift CallControl.swift CallMonitor.swift PhoneView.swift DesignSystem.swift Tests/SMSTests.swift Tests/PhoneTests.swift Tests/Regression.swift \
    -o "$temp/regression"
"$temp/regression"
if grep -En '\.(acceptCallOnPhone|connectSCO|transferAudioToComputer|transferAudioToPhone)\(' *.swift; then
    echo '应用及探针不得主动转移通话音频'
    exit 1
fi
if grep -En '\.(acceptCall|endCall|dialNumber)\(' AppModel.swift HFPAlerts.swift HarmonyCore.swift HarmonyApp.swift PhoneView.swift PanelView.swift hfp_probe.swift; then
    echo '通话操作只能经过受控的 HFP 适配器'
    exit 1
fi
