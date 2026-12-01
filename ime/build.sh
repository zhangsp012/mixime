#!/bin/bash
# 编译输入法，产物在 ime/build/Mixime.app。只用命令行工具，不需要 Xcode。
# 产物是自包含的：Rime 引擎、插件、依赖库、雾凇拼音词库（含编译好的词典）都在 App 里，
# 别的 Mac 不用装 Homebrew，双击 App 就能安装。
#   1. 从 prototype/engine.py 导出提示词和默认配置
#   2. 用 swiftc 编译 Sources/*.swift，链接 Homebrew 装的 Rime 引擎（编译这台机器要 brew install librime）
#   3. 把 librime 和依赖库带进 App（tools/bundle_libs.py）
#   4. 把雾凇拼音和编译好的词典带进 App（没有就先下载到 ~/.mixime/rime-ice），附上各个库的许可证
#   5. 签名：默认临时签名（ad-hoc），没有经过苹果公证。
#      API key 由输入法自己存、读取不弹窗，所以签名每次变也没关系：重新编译后用 --import-key 再存一次 key 就行。
#      MIXIME_SIGN_ID="证书名" 可以改用固定证书签名（证书得先授权给 codesign，否则会弹窗）。
#      钥匙串里有名为「Mixime Local Signing」的代码签名证书时自动用它：签名固定后，更新 Mixime 不用再重开
#      辅助功能权限、重新存 key。第一次用时钥匙串会弹窗，点「始终允许」一次就行（只点「允许」会每个文件弹一次）
set -euo pipefail
cd "$(dirname "$0")"

APP=build/Mixime.app
# 导出提示词和带库的脚本只用 Python 标准库：有原型的 venv 就用它，否则找一个 3.10 以上的 python3
PY=../prototype/.venv/bin/python
if [ ! -x "$PY" ]; then
  PY=""
  for c in python3.13 python3.12 python3.11 python3.10 python3; do
    if command -v "$c" >/dev/null && "$c" -c 'import sys; sys.exit(sys.version_info < (3, 10))' 2>/dev/null; then
      PY="$(command -v "$c")"; break
    fi
  done
  [ -n "$PY" ] || { echo "需要 Python 3.10 或更新：brew install python"; exit 1; }
fi
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/tmp

echo "== 导出提示词"
"$PY" export_prompt.py "$APP/Contents/Resources"

echo "== 编译"
[ -f /opt/homebrew/include/rime_api.h ] || { echo "缺少 Rime 引擎：先运行 brew install librime"; exit 1; }
SDK="$(xcrun --show-sdk-path)"
EXTRA=()
# 有些机器的命令行工具里残留旧版 module.modulemap，和新版 bridging.modulemap 重复定义 SwiftBridging，
# 编译会报 redefinition of module。这里只在编译时把旧文件遮住，不改系统目录。
SWIFT_INC=/Library/Developer/CommandLineTools/usr/include/swift
if [ -f "$SWIFT_INC/module.modulemap" ] && [ -f "$SWIFT_INC/bridging.modulemap" ]; then
  : > build/tmp/empty.modulemap
  cat > build/tmp/overlay.yaml <<EOF
{ 'version': 0, 'roots': [ { 'name': '$SWIFT_INC', 'type': 'directory',
  'contents': [ { 'name': 'module.modulemap', 'type': 'file', 'external-contents': '$PWD/build/tmp/empty.modulemap' } ] } ] }
EOF
  EXTRA=(-vfsoverlay build/tmp/overlay.yaml -Xcc -ivfsoverlay -Xcc build/tmp/overlay.yaml)
fi
xcrun swiftc -O -swift-version 5 -module-name Mixime -target arm64-apple-macos13.0 -sdk "$SDK" \
  ${EXTRA[@]+"${EXTRA[@]}"} \
  -import-objc-header Sources/RimeBridge.h -I /opt/homebrew/include -L /opt/homebrew/lib -lrime \
  -framework Cocoa -framework InputMethodKit -framework Carbon -framework Security -framework NaturalLanguage -framework ServiceManagement -lsqlite3 \
  Sources/*.swift -o "$APP/Contents/MacOS/Mixime"

echo "== 打包"
cp Info.plist "$APP/Contents/Info.plist"
cp Resources/menuicon.tiff "$APP/Contents/Resources/"
# 输入法和「简体中文」模式在系统菜单里显示的名字（没有它菜单里会显示 local.mixime.inputmethod.Mixime.Hans 这种编号）
cp -R Resources/*.lproj "$APP/Contents/Resources/"
mkdir -p "$APP/Contents/Resources/terms"
cp ../prototype/terms/*.txt "$APP/Contents/Resources/terms/"

echo "== 带上 Rime 引擎和依赖库"
SIGN_ID="${MIXIME_SIGN_ID:-}"
if [ -z "$SIGN_ID" ]; then
  # 自签名证书系统标为「不受信任」，按名字找不到，用它的指纹
  SIGN_ID="$(security find-identity -p codesigning 2>/dev/null | awk '/"Mixime Local Signing"/ {print $2; exit}')"
fi
SIGN_ID="${SIGN_ID:--}"
export MIXIME_SIGN_ID="$SIGN_ID"
"$PY" tools/bundle_libs.py "$APP"

echo "== 带上雾凇拼音"
# 雾凇拼音的源文件放在 ~/.mixime/rime-ice（MIXIME_RIME_ICE 可以改），没有就下载最新版。
# 词典在 build/tmp 里单独编译，不碰 ~/.mixime/rime（正在用的输入法的用户数据）
RIME_ICE="${MIXIME_RIME_ICE:-$HOME/.mixime/rime-ice}"
if [ ! -f "$RIME_ICE/rime_ice.schema.yaml" ]; then
  git clone --depth 1 https://github.com/iDvel/rime-ice.git "$RIME_ICE"
fi
STAGE=build/tmp/rime-user
mkdir -p "$STAGE"
printf 'patch:\n  schema_list:\n    - schema: rime_ice\n' > "$STAGE/default.custom.yaml"
/opt/homebrew/bin/rime_deployer --build "$STAGE" "$RIME_ICE" "$STAGE/build" > build/tmp/deploy.log 2>&1 \
  || { echo "词库编译失败，见 build/tmp/deploy.log"; exit 1; }
SS="$APP/Contents/SharedSupport/rime-ice"
mkdir -p "$SS"
rsync -a --exclude .git --exclude /build "$RIME_ICE/" "$SS/"
rsync -a "$STAGE/build/" "$SS/build/"   # 编译好的词典：新机器上不用再编译

echo "== 许可证"
LIC="$APP/Contents/Resources/licenses"
mkdir -p "$LIC/mixime" "$LIC/rime-ice"
cp ../LICENSE "$LIC/mixime/LICENSE"
cp ../THIRD_PARTY_NOTICES.md "$LIC/"
cp "$RIME_ICE/LICENSE" "$LIC/rime-ice/LICENSE"
RIME_ICE_REV="$(git -C "$RIME_ICE" rev-parse HEAD 2>/dev/null || echo 未知)"
echo "雾凇拼音（rime-ice）：https://github.com/iDvel/rime-ice 提交 $RIME_ICE_REV" >> "$LIC/versions.txt"

echo "== 签名（$([ "$SIGN_ID" = "-" ] && echo "临时签名" || echo "固定证书 $SIGN_ID")）"
codesign --force --sign "$SIGN_ID" "$APP"
# 编译目录里这份不要留在系统登记里，免得系统启动输入法时挑中它（只认 ~/Library/Input Methods 里那份）
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$APP" 2>/dev/null || true
rm -rf build/tmp
echo "完成：ime/$APP"
