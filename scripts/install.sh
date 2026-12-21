#!/bin/bash
# 安装随声到 ~/Library/Input Methods 并启动
set -euo pipefail
cd "$(dirname "$0")/.."

[ -d build/SuiSheng.app ] || ./scripts/build.sh

DEST="$HOME/Library/Input Methods"
SUPPORT="$HOME/Library/Application Support/SuiSheng"

echo "==> 停止正在运行的随声"
pkill -x SuiSheng 2>/dev/null || true
sleep 0.5

echo "==> 复制到 $DEST"
mkdir -p "$DEST"
rm -rf "$DEST/SuiSheng.app"
cp -R build/SuiSheng.app "$DEST/"

# 刷新 LaunchServices、IMKLaunchAgent、顶栏输入法图标与光标切换胶囊缓存
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST/SuiSheng.app" 2>/dev/null || true
killall IMKLaunchAgent TextInputMenuAgent CursorUIViewService 2>/dev/null || true
sleep 0.3

mkdir -p "$SUPPORT"
if [ ! -f "$SUPPORT/suisheng.env" ]; then
  cp suisheng.env.example "$SUPPORT/suisheng.env"
  echo "==> 已创建凭证文件（留空）：$SUPPORT/suisheng.env"
fi

echo "==> 启动"
open "$DEST/SuiSheng.app"

cat <<EOF

安装完成（v0.3.12-aec）。
  1. 在引导窗口或「设置 → 权限」中开启：麦克风、随声输入法、辅助功能（自动进输入框）。
  2. 在「设置 → 语音识别」粘贴豆包 API Key 并测试连接。
  3. 切到「随声」输入法即可开口输入；切去其他输入法自动关麦。
EOF
