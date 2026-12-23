#!/bin/zsh
# 调试通道探测：确认 hdc 能连上手机、能取画面、能注入点击。
#
# 用法：./hdc_probe.command <手机IP:端口>
#   手机端口在「设置 → 系统 → 开发者选项 → 无线调试」里显示。
#
# 只连一次、只取一张图、点一下测试坐标，不改手机上的任何东西。

cd "$(dirname "$0")"
export DYLD_LIBRARY_PATH="$PWD/tools/hdc"
HDC="$PWD/tools/hdc/hdc"
TARGET="$1"

if [[ -z "$TARGET" ]]; then
  echo "用法：./hdc_probe.command <手机IP:端口>"
  echo "例：  ./hdc_probe.command 192.168.1.23:41234"
  exit 1
fi

echo "== 结束可能残留的 hdc 服务（若灵犀互联正在投屏，连接会断）"
"$HDC" kill >/dev/null 2>&1

echo "== 连接 $TARGET"
"$HDC" tconn "$TARGET"
echo "   手机上若弹出「允许调试」，点允许。"

echo "== 设备列表"
"$HDC" list targets -v

echo "== 设备信息"
"$HDC" shell param get const.product.model 2>&1
"$HDC" shell param get const.ohos.apiversion 2>&1

echo "== 截图"
"$HDC" shell snapshot_display -f /data/local/tmp/probe.jpeg 2>&1
"$HDC" file recv /data/local/tmp/probe.jpeg /tmp/hdc_probe.jpeg 2>&1
if [[ -f /tmp/hdc_probe.jpeg ]]; then
  echo "   已存 /tmp/hdc_probe.jpeg（$(stat -f%z /tmp/hdc_probe.jpeg) 字节）"
else
  echo "   ✗ 没取到截图"
fi

echo "== 注入一次点击（屏幕中上部，540,1200）"
"$HDC" shell uitest uiInput click 540 1200 2>&1
echo "   exit=$?"

echo ""
echo "== 完成。截图看一眼，重新点一次截图对比是否有效果"
