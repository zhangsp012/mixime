#!/usr/bin/env python3
"""把 Homebrew 装的 Rime 引擎（librime）、它的插件和依赖库复制进 Mixime.app，改成从 App 内部加载。
这样别的 Mac 不用装 Homebrew。build.sh 会调用：

    python3 tools/bundle_libs.py build/Mixime.app

  Contents/Frameworks/                librime.1.dylib 和依赖库（glog、opencc、leveldb……）
  Contents/Frameworks/rime-plugins/   librime-lua 等插件（librime 会在自己旁边的 rime-plugins 里找插件）
  Contents/Resources/licenses/        这些库的许可证（BSD 等许可证要求二进制分发时附上）
  主程序加一条搜索路径 @executable_path/../Frameworks，所有对 /opt/homebrew 的引用改成 @rpath/<文件名>

许可证从 /opt/homebrew/Cellar/<包>/<版本>/ 下的 LICENSE*、COPYING* 复制；Homebrew 没装许可证文件的
（4 个 Rime 插件、Lua）放在 ime/licenses/<名字>/ 里，一起复制。缺许可证就报错，不打包。
"""
from __future__ import annotations

import glob
import os
import shutil
import subprocess
import sys

HOMEBREW = "/opt/homebrew"
LICENSE_PATTERNS = ("LICENSE*", "LICENCE*", "COPYING*")
VENDORED_LICENSES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "licenses")


def run(*args: str) -> str:
    return subprocess.run(args, check=True, capture_output=True, text=True).stdout


def homebrew_deps(path: str) -> list[str]:
    lines = run("otool", "-L", path).splitlines()[1:]
    return [l.split()[0] for l in lines if l.strip().startswith(HOMEBREW)]


def cellar_package(real: str) -> tuple[str, str] | None:
    """/opt/homebrew/Cellar/glog/0.7.1/lib/libglog.2.dylib -> ("glog", "0.7.1")"""
    prefix = f"{HOMEBREW}/Cellar/"
    if not real.startswith(prefix):
        return None
    pkg, ver = real[len(prefix):].split("/")[:2]
    return pkg, ver


def copy_licenses(app: str, sources: list[str], plugins: list[str]) -> int:
    """把带进 App 的库的许可证放到 Contents/Resources/licenses/<包>/，返回包的个数"""
    out = os.path.join(app, "Contents/Resources/licenses")
    os.makedirs(out, exist_ok=True)
    vendored = sorted(os.listdir(VENDORED_LICENSES)) if os.path.isdir(VENDORED_LICENSES) else []
    packages = dict(p for p in map(cellar_package, sources) if p)
    missing = []
    for pkg, ver in sorted(packages.items()):
        files = [f for pat in LICENSE_PATTERNS for f in glob.glob(f"{HOMEBREW}/Cellar/{pkg}/{ver}/{pat}")]
        if files:
            os.makedirs(os.path.join(out, pkg), exist_ok=True)
            for f in files:
                shutil.copy2(f, os.path.join(out, pkg))
        elif pkg not in vendored:
            missing.append(pkg)
    missing += [n for n in (os.path.basename(p).removesuffix(".dylib") for p in plugins) if n not in vendored]
    if missing:
        sys.exit(f"这些库找不到许可证文件，请放进 ime/licenses/<名字>/LICENSE：{missing}")
    for name in vendored:
        shutil.copytree(os.path.join(VENDORED_LICENSES, name), os.path.join(out, name), dirs_exist_ok=True)
    with open(os.path.join(out, "versions.txt"), "w") as f:
        f.write("App 里带的库（来自 Homebrew）：\n")
        f.writelines(f"{pkg} {ver}\n" for pkg, ver in sorted(packages.items()))
        f.write("Rime 插件（随 librime 一起编译）：" + "、".join(os.path.basename(p) for p in plugins) + "\n")
    return len(packages)


def main() -> None:
    app = sys.argv[1]
    exe = os.path.join(app, "Contents/MacOS/Mixime")
    fw = os.path.join(app, "Contents/Frameworks")
    plugins_dir = os.path.join(fw, "rime-plugins")
    os.makedirs(plugins_dir, exist_ok=True)

    # 1. 找出全部要带的库：librime + 插件，再顺着依赖一直找下去
    plugins = sorted(glob.glob(f"{HOMEBREW}/lib/rime-plugins/*.dylib"))
    queue = [f"{HOMEBREW}/opt/librime/lib/librime.1.dylib"] + plugins
    copied: dict[str, str] = {}  # 引用时用的文件名 -> App 里的路径
    sources: list[str] = []      # 复制来源（Homebrew 里的真实路径），用来找许可证
    while queue:
        ref = queue.pop(0)
        name = os.path.basename(ref)
        if name in copied:
            continue
        dest = os.path.join(plugins_dir if ref in plugins else fw, name)
        shutil.copy2(os.path.realpath(ref), dest)
        sources.append(os.path.realpath(ref))
        os.chmod(dest, 0o755)
        copied[name] = dest
        queue += homebrew_deps(ref)

    # 2. 改引用：自己的 id 改成 @rpath/<文件名>，对 /opt/homebrew 的引用也改成 @rpath/<文件名>
    for name, path in list(copied.items()) + [("Mixime", exe)]:
        args = ["install_name_tool"]
        if path != exe:
            args += ["-id", f"@rpath/{name}"]
        for dep in homebrew_deps(path):
            args += ["-change", dep, f"@rpath/{os.path.basename(dep)}"]
        if len(args) > 1:
            run(*args, path)
    rpaths = run("otool", "-l", exe)
    if "@executable_path/../Frameworks" not in rpaths:
        run("install_name_tool", "-add_rpath", "@executable_path/../Frameworks", exe)

    # 3. 改过的库签名会失效，逐个重新签名（用 build.sh 选好的身份；整个 App 最后在 build.sh 里再签一次）
    identity = os.environ.get("MIXIME_SIGN_ID", "-")
    for path in copied.values():
        run("codesign", "--force", "--sign", identity, path)

    # 4. 检查：App 里不应再有任何对 /opt/homebrew 的引用
    leftovers = [(p, d) for p in list(copied.values()) + [exe] for d in homebrew_deps(p)]
    if leftovers:
        sys.exit(f"还有对 Homebrew 的引用：{leftovers}")
    # 5. 许可证
    n_packages = copy_licenses(app, sources, plugins)
    size = sum(os.path.getsize(p) for p in copied.values()) / 1e6
    print(f"带上了 {len(copied)} 个库（{size:.1f} MB），其中插件 {len(plugins)} 个；{n_packages} 个包的许可证")


if __name__ == "__main__":
    main()
