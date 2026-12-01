#!/usr/bin/env python3
"""用户词表：手写词表 + 从代码仓库扫描出的标识符。

    python3 terms.py scan ~/code/orders ~/code/web -o terms/code.txt
    python3 terms.py show                     # 看看现在会加载哪些词

terms/ 目录下所有 .txt 都会被加载，每行一个词，# 开头是注释。
"""
from __future__ import annotations

import argparse
import os
import re
from collections import Counter, defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
DEFAULT_TERMS_DIR = HERE / "terms"

SKIP_DIRS = {
    ".git", ".hg", ".svn", "node_modules", "vendor", "dist", "build", "out", "target",
    ".venv", "venv", "env", "__pycache__", ".next", ".nuxt", ".idea", ".vscode",
    "Pods", "DerivedData", ".gradle", ".cache", "coverage", ".tox", ".mypy_cache",
}
CODE_EXTS = {
    ".py", ".go", ".ts", ".tsx", ".js", ".jsx", ".mjs", ".swift", ".m", ".mm", ".h",
    ".c", ".cc", ".cpp", ".hpp", ".java", ".kt", ".kts", ".scala", ".rs", ".rb", ".php",
    ".cs", ".lua", ".sh", ".sql", ".proto", ".graphql", ".vue", ".svelte", ".dart",
}
CONFIG_EXTS = {".yaml", ".yml", ".toml", ".json", ".ini", ".env", ".tf"}
CONFIG_NAMES = {"Dockerfile", "Makefile", "Procfile", "Justfile"}
MAX_FILE_BYTES = 1_000_000

IDENT_RE = re.compile(r"\b[A-Za-z_][A-Za-z0-9_]{3,39}\b")
KEBAB_RE = re.compile(r"\b[a-z][a-z0-9]*(?:-[a-z0-9]+)+\b")  # orders-service，只在配置文件里认
DEF_RE = re.compile(
    r"\b(?:def|func|function|class|struct|interface|type|enum|protocol|trait|fn|"
    r"const|let|var|val|service|rpc|message)\s+([A-Za-z_][A-Za-z0-9_]{3,39})"
)
CAMEL_RE = re.compile(r"[a-z][A-Z]|[A-Z]{2}[a-z]")


def looks_like_identifier(tok: str) -> bool:
    """有驼峰或下划线的才算，普通英文单词模型本来就认识，不用占词表。"""
    if tok.startswith("__") or tok.isdigit():
        return False
    if "_" in tok.strip("_") and any(c.isalpha() for c in tok):
        return True
    return bool(CAMEL_RE.search(tok))


def iter_files(roots: list[Path]):
    for root in roots:
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS and not d.startswith(".")]
            for name in filenames:
                p = Path(dirpath, name)
                if p.suffix in CODE_EXTS or p.suffix in CONFIG_EXTS or name in CONFIG_NAMES:
                    try:
                        if p.stat().st_size <= MAX_FILE_BYTES:
                            yield p
                    except OSError:
                        continue


def scan_code(roots: list[Path], max_terms: int = 400) -> list[str]:
    files_with: dict[str, set[Path]] = defaultdict(set)  # 词 -> 出现过的文件
    defined: Counter[str] = Counter()                     # 词 -> 被定义的次数
    for p in iter_files(roots):
        try:
            text = p.read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        is_config = p.suffix in CONFIG_EXTS or p.name in CONFIG_NAMES
        for tok in IDENT_RE.findall(text):
            if looks_like_identifier(tok):
                files_with[tok].add(p)
        for tok in DEF_RE.findall(text):
            defined[tok] += 1
            files_with[tok].add(p)
        if is_config:
            for tok in KEBAB_RE.findall(text):
                if 5 <= len(tok) <= 40:
                    files_with[tok].add(p)
    # 项目目录名本身也常被提到
    root_names = {root.resolve().name for root in roots}

    def score(tok: str) -> float:
        # 在自己代码里定义过的名字比调用的库函数更重要
        return len(files_with[tok]) + 5 * defined[tok]

    # 普通英文单词（list、create、retrieve）模型本来就认识，只保留标识符和服务名
    candidates = [t for t in files_with if looks_like_identifier(t) or "-" in t]
    candidates.sort(key=lambda t: (-score(t), t))
    candidates = sorted(root_names) + [t for t in candidates if t not in root_names]
    return candidates[:max_terms]


def load_terms_dir(d: Path = DEFAULT_TERMS_DIR) -> list[str]:
    terms: list[str] = []
    seen: set[str] = set()
    if not d.exists():
        return terms
    for f in sorted(d.glob("*.txt")):
        for line in f.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if line and not line.startswith("#") and line not in seen:
                seen.add(line)
                terms.append(line)
    return terms


def merge_terms(*lists: list[str]) -> list[str]:
    out: list[str] = []
    seen: set[str] = set()
    for lst in lists:
        for t in lst:
            if t not in seen:
                seen.add(t)
                out.append(t)
    return out


def main() -> None:
    p = argparse.ArgumentParser(description="用户词表工具")
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("scan", help="扫描代码仓库，生成标识符词表")
    s.add_argument("roots", nargs="+", type=Path)
    s.add_argument("-o", "--output", type=Path, default=DEFAULT_TERMS_DIR / "code.txt")
    s.add_argument("--max", type=int, default=400, help="最多保留多少个（太多会拖慢请求）")
    sh = sub.add_parser("show", help="列出会被加载的词")
    sh.add_argument("--dir", type=Path, default=DEFAULT_TERMS_DIR)
    args = p.parse_args()

    if args.cmd == "scan":
        roots = [r.expanduser() for r in args.roots]
        missing = [r for r in roots if not r.is_dir()]
        if missing:
            p.error(f"目录不存在：{', '.join(map(str, missing))}")
        terms = scan_code(roots, args.max)
        args.output.parent.mkdir(parents=True, exist_ok=True)
        header = f"# 由 terms.py scan 生成，来源：{', '.join(map(str, roots))}\n"
        args.output.write_text(header + "\n".join(terms) + "\n", encoding="utf-8")
        print(f"写入 {len(terms)} 个词到 {args.output}")
        print("前 30 个：", ", ".join(terms[:30]))
    else:
        terms = load_terms_dir(args.dir)
        print(f"{len(terms)} 个词（来自 {args.dir}）")
        print("\n".join(terms))


if __name__ == "__main__":
    main()
