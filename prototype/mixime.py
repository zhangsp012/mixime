#!/usr/bin/env python3
"""中英混输 + 自动纠错 原型：交互试打。

    python3 mixime.py                              # 交互模式
    python3 mixime.py --app "VS Code" --window "orders-service — handler.go"
    python3 mixime.py "wo jintain yao qu kai meetng"
    python3 mixime.py --model claude-haiku-5-5        # 换成 Claude
    python3 mixime.py --list-models                   # 看账号里有哪些模型

交互模式里每一行相当于"打完一句、按回车上屏"，结果会存进本地历史，
后面的句子会自动带上同一个 App 里最近的历史作为上下文。
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from engine import (API_ERRORS, PUNCT_MODES, DEFAULT_MODEL, EFFORT_CHOICES, Converter, InputContext, Result,
                    describe_error, list_models, missing_key)
from history import DEFAULT_DB, History
from terms import DEFAULT_TERMS_DIR, load_terms_dir, merge_terms

HELP = """命令：
  :app 名字        切换当前 App（比如 :app 微信、:app VS Code）
  :win 标题        设置窗口标题（聊天对象、文件名、项目名都可以）
  :before 文字     设置输入框里光标前已有的文字（模拟接着一段话往下打）
  :hist            查看当前会带上的历史
  :forget          清空本地历史
  :q               退出"""


def print_result(r: Result) -> None:
    print(f"  {r.text}")
    if r.fixes:
        print("  纠错：" + "，".join(f"{f['from']} → {f['to']}" for f in r.fixes))
    cache = f"，缓存命中 {r.cache_read_tokens}" if r.cache_read_tokens else ""
    print(f"  [{r.latency_ms:.0f} ms · {r.model} · 输入 {r.input_tokens + r.cache_read_tokens + r.cache_write_tokens}"
          f"{cache} / 输出 {r.output_tokens} tokens]")


def repl(conv: Converter, hist: History | None, app: str, window: str) -> None:
    print(f"中英混输原型 · {conv.model} · effort {conv.effort} · App「{app or '未设置'}」")
    print("直接敲原始字母串，回车转换。:help 查看命令。")
    before = ""
    while True:
        try:
            raw = input("> ").strip()
        except (EOFError, KeyboardInterrupt):
            print()
            return
        if not raw:
            continue
        cmd, _, arg = raw.partition(" ")
        if cmd in (":q", ":quit", ":exit"):
            return
        if cmd == ":help":
            print(HELP)
            continue
        if cmd == ":app":
            app = arg.strip()
            print(f"  App：{app or '（未设置）'}")
            continue
        if cmd == ":win":
            window = arg.strip()
            print(f"  窗口：{window or '（未设置）'}")
            continue
        if cmd == ":before":
            before = arg
            print(f"  光标前：{before or '（无）'}")
            continue
        if cmd == ":hist":
            print(hist.recent(app, window) if hist else "  （历史已关闭）")
            continue
        if cmd == ":forget":
            if hist:
                hist.clear()
            print("  本地历史已清空")
            continue

        ctx = InputContext(app=app, window=window, before_cursor=before,
                           history=hist.recent(app, window) if hist else "")
        try:
            r = conv.convert(raw, ctx)
        except API_ERRORS as e:
            print(f"  ✗ {describe_error(e)}（输入法里这时直接用本地 Rime 的结果）")
            continue
        print_result(r)
        if hist:
            hist.add(app=app, window=window, raw=raw, text=r.text, fixes=r.fixes, model=r.model)
        before = ""  # 这句已经"发出去"了，输入框清空


def main() -> None:
    p = argparse.ArgumentParser(description="中英混输 + 自动纠错 原型")
    p.add_argument("raw", nargs="?", help="原始字母串；不给就进入交互模式")
    p.add_argument("--model", default=DEFAULT_MODEL, help=f"gpt-* 走 OpenAI，claude-* 走 Claude（默认 {DEFAULT_MODEL}）")
    p.add_argument("--effort", choices=EFFORT_CHOICES, help="推理深度；GPT 默认 none，Claude 默认 low")
    p.add_argument("--punct", choices=list(PUNCT_MODES), default="auto",
                   help="auto 自动整理标点（默认）；comma / space / none 只用你打的标点，分句空格分别变逗号、保留、去掉")
    p.add_argument("--app", default="", help="当前 App")
    p.add_argument("--window", default="", help="窗口标题")
    p.add_argument("--before", default="", help="光标前已有的文字（单次模式用）")
    p.add_argument("--terms-dir", type=Path, default=DEFAULT_TERMS_DIR)
    p.add_argument("--db", type=Path, default=DEFAULT_DB, help="本地历史数据库")
    p.add_argument("--no-history", action="store_true", help="不读也不写本地历史")
    p.add_argument("--dry-run", action="store_true", help="只打印请求，不调用 API")
    p.add_argument("--list-models", action="store_true", help="列出账号里能用的模型")
    args = p.parse_args()

    if args.list_models:
        try:
            list_models()
        except API_ERRORS as e:
            sys.exit(f"✗ {describe_error(e)}")
        return

    hist = None if args.no_history else History(args.db)
    terms = merge_terms(load_terms_dir(args.terms_dir), hist.frequent_terms() if hist else [])
    conv = Converter(model=args.model, effort=args.effort, punct=args.punct, terms=terms)

    if args.dry_run:
        ctx = InputContext(app=args.app, window=args.window, before_cursor=args.before,
                           history=hist.recent(args.app, args.window) if hist else "")
        req = conv.build_request(args.raw or "wo jintain yao qu kai meetng", ctx)
        print(json.dumps(req, ensure_ascii=False, indent=2))
        return
    if key := missing_key(args.model):
        sys.exit(f"✗ 没设置 {key}（见 README「准备」第 3 步）")
    if args.raw is None:
        repl(conv, hist, args.app, args.window)
        return
    ctx = InputContext(app=args.app, window=args.window, before_cursor=args.before,
                       history=hist.recent(args.app, args.window) if hist else "")
    try:
        r = conv.convert(args.raw, ctx)
    except API_ERRORS as e:
        print(f"✗ {describe_error(e)}", file=sys.stderr)
        sys.exit(1)
    print_result(r)
    if hist:
        hist.add(app=args.app, window=args.window, raw=args.raw, text=r.text, fixes=r.fixes, model=r.model)


if __name__ == "__main__":
    main()
