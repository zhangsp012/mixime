#!/bin/bash
# 开发时用：把刚编译好的 build/Mixime.app 装到这台 Mac 上。
# 复制到 ~/Library/Input Methods、注册、准备词库、从旧版接过 API key。不「启用」（原因见 main.swift 的 --install）：
# 第一次装要在系统设置里手动添加，或者双击 build/Mixime.app 用安装窗口装。装完用
#   env -i HOME="$HOME" /usr/bin/open ~/Library/Input\ Methods/Mixime.app
# 启动（不带终端的环境变量，才看得出 key 读不读得到；第一次启动时会清掉过时的输入法名单缓存）
set -euo pipefail
cd "$(dirname "$0")"
[ -d build/Mixime.app ] || { echo "先运行 ./build.sh"; exit 1; }
build/Mixime.app/Contents/MacOS/Mixime --install 2>/dev/null
