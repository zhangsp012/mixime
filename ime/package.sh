#!/bin/bash
# 打一个给其他 Mac 用的安装包：ime/dist/Mixime-<版本>.zip
# 自包含：Rime 引擎、雾凇拼音词库都在 App 里，对方不用装 Homebrew，双击 App 按窗口提示安装。
set -euo pipefail
cd "$(dirname "$0")"

./build.sh
VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Info.plist)"
NAME="Mixime-$VERSION"
OUT="dist/$NAME"
rm -rf dist
mkdir -p "$OUT"
cp -R build/Mixime.app "$OUT/"
# 源代码地址：MIXIME_REPO_URL，没设就用 git 的 origin（git@github.com:a/b.git 也换成 https 的写法）
REPO_URL="${MIXIME_REPO_URL:-$(git -C .. remote get-url origin 2>/dev/null || true)}"
REPO_URL="$(printf '%s' "$REPO_URL" | sed -E 's#^git@([^:]+):#https://\1/#; s#\.git$##')"
{
cat <<'TXT'
Mixime 混输：雾凇拼音 + 大模型优化第 1 个候选的 macOS 输入法

要求：Apple 芯片（M1 及以后）的 Mac，macOS 15 或更新。
需要一个 OpenAI API Key（或者公司内部的 OpenAI 兼容网关）。没有 key 也能用，只是没有 AI 候选。

安装
1. 双击打开 Mixime.app。
   如果提示「无法打开」或「Apple 无法验证……」：先点「完成」，
   再打开「系统设置 → 隐私与安全性」，往下找到关于 Mixime 的提示，点「仍要打开」，输入开机密码确认，
   然后再双击一次 Mixime.app，在弹窗里点「打开」。
   （Mixime 没有经过苹果公证，所以会这样提示，不是病毒。）
2. 在窗口里点「安装」，等几秒。装好后会换成「Mixime 设置」窗口。
3. 设置窗口第 1 步：显示「✓ 已加进输入法列表」就好了（系统问「Allow Mixime to enable Mixime?」时点 Allow）。
   显示「还要手动加一下」时，点「打开键盘设置」，在「输入法」那一行点「编辑…」→ 左下角「+」
   →「简体中文」→「Mixime 混输」→「添加」。
4. 第 2 步：点「去 OpenAI 创建 key」，新建一个 key 并复制，粘贴到窗口里，点「验证并保存」。
   公司内部网关：装好后在菜单「设置…」的「模型服务」里填接口地址、模型名和 key，点「测试并使用」。
5. （可选）第 3 步：点「允许…」，在打开的系统设置「辅助功能」里打开 Mixime。
   这样它能读到窗口标题（比如聊天的会话名、文件名），帮模型判断语境。只读标题，不截屏；不开也能正常打字。
6. 按 🌐 键（或 Control + 空格）切换到「Mixime 混输」就能用了。
   装之前就开着的 App 如果切不到 Mixime、或者按 🌐 就闪退，把那个 App 退出再打开一次。

使用
- 和普通拼音输入法一样打字、出候选；停顿一下，第 1 个候选会换成大模型优化过的整句（带 AI 标记）。
- 中英文、代码名字可以混着打，不用切换：wojintianyaoqukai meeting → 我今天要去开 meeting
- 回车或数字 1：上屏第 1 个候选。数字 2-9：选其他候选。
- 打字中途的空格只是分隔符，不上屏，英文单词之间照常打空格。
- Shift + 回车：上屏原始字母。想打英文单词或名字（ant、zhangsan）时，也可以选带 abc 标记的候选。
- 菜单栏的「混」字图标：切换模型、开关 AI 候选、设置 key、看今天和本月花了多少钱（默认每天最多 $0.10）。

出问题时
- 打不了字：先按 🌐 切回别的输入法。再双击 Mixime.app（会启动 Mixime 并打开设置窗口），看第 1 步是不是 ✓；
  只有某个 App 里打不了字就重开那个 App；还不行就把 ~/.mixime/ime.log 发给维护者。
- 卸载：在「系统设置 → 键盘 → 输入法：编辑…」里删掉 Mixime，然后删除 ~/Library/Input Methods/Mixime.app。

密码框里 Mixime 不工作，也不会把内容发给模型。
TXT
echo
echo "许可证：GPL-3.0。第三方许可证在 Mixime.app/Contents/Resources/licenses 里。"
if [ -n "$REPO_URL" ]; then echo "源代码和完整说明：$REPO_URL"; fi
} > "$OUT/安装说明.txt"
(cd dist && ditto -c -k --keepParent "$NAME" "$NAME.zip")
# 安装包目录里这份也不要留在系统登记里（同 build.sh）
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$PWD/$OUT/Mixime.app" 2>/dev/null || true
rm -rf "$OUT"   # 只留 zip：多一份解压好的 App，就多一个被系统误当成输入法启动的副本
echo
echo "安装包：ime/dist/$NAME.zip（$(du -h "dist/$NAME.zip" | cut -f1)）"
