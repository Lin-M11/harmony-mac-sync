#!/bin/zsh
# 正文请求写法探测
#
# 用法一（推荐）：在 Finder 里双击本文件
# 用法二：在终端里执行 ./run_body_probe.command
#
# 做什么：连上手机，进收件箱取一次列表，拿最新一条短信的 handle，
#         依次用几种候选写法请求它的正文，看手机接受哪一种。
#         命中的那种会固定下来，用于长短信取回完整正文。
#
# 结果：终端里直接看，同时落在 ~/Library/Application Support/HarmonySync/sync.log

cd "$(dirname "$0")" || exit 1

echo "========================================"
echo " 正文请求写法探测"
echo "========================================"
echo ""

./HarmonyCLI.bin --body-probe

echo ""
echo "运行日志：~/Library/Application Support/HarmonySync/sync.log"
echo ""
echo "按回车关闭窗口"
read -r _
