#!/usr/bin/env python3
"""用测试集评估不同模型的准确率和延迟。

    python3 bench.py                                    # 默认模型
    python3 bench.py --models gpt-6-luna,gpt-6.1-terra,claude-haiku-5-5   # GPT 和 Claude 可以混着比
    python3 bench.py --ablate                           # 同时跑"有上下文 / 没上下文"，看历史有没有用
    python3 bench.py --dry-run                          # 只检查测试集格式

testset.tsv 每行：原始按键<TAB>期望结果[<TAB>App[<TAB>历史]]
  - 期望结果可以用 " || " 隔开写多个都算对的答案
  - 历史里多条用 " // " 隔开，按时间先后
  - # 开头是注释
"""
from __future__ import annotations

import argparse
import json
import re
import statistics
import sys
import unicodedata
from dataclasses import dataclass, field
from pathlib import Path

from engine import API_ERRORS, PUNCT_MODES, DEFAULT_MODEL, EFFORT_CHOICES, Converter, InputContext, describe_error
from terms import DEFAULT_TERMS_DIR, load_terms_dir

HERE = Path(__file__).resolve().parent
LATENCY_BUDGET_MS = 1000
_LOOSE_DROP = re.compile(r"[\s，。,.!！?？、：:；;\"'“”‘’]")


@dataclass
class Case:
    line: int
    raw: str
    expected: list[str]
    app: str = ""
    history: list[str] = field(default_factory=list)

    def context(self) -> InputContext:
        return InputContext(app=self.app, history="\n".join(self.history))


def load_cases(path: Path) -> list[Case]:
    cases = []
    for n, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        cols = line.split("\t")
        if len(cols) < 2 or not cols[0].strip() or not cols[1].strip():
            raise ValueError(f"{path}:{n} 至少要有 原始按键 和 期望结果 两列（用 Tab 分隔）")
        expected = [e.strip() for e in cols[1].split("||") if e.strip()]
        app = cols[2].strip() if len(cols) > 2 else ""
        history = [h.strip() for h in cols[3].split("//") if h.strip()] if len(cols) > 3 else []
        cases.append(Case(n, cols[0].strip(), expected, app, history))
    return cases


def loose(s: str) -> str:
    """去掉空格和标点、忽略大小写：只看转换和纠错对不对，不看排版。"""
    return _LOOSE_DROP.sub("", s).casefold()


def percentile(values: list[float], p: float) -> float:
    if not values:
        return 0.0
    values = sorted(values)
    k = (len(values) - 1) * p
    lo, hi = int(k), min(int(k) + 1, len(values) - 1)
    return values[lo] + (values[hi] - values[lo]) * (k - lo)


def run(conv: Converter, cases: list[Case], use_context: bool, verbose: bool) -> dict:
    # 预热一次：结构化输出第一次要编译语法，提示词缓存也要先写入，不计入统计
    try:
        conv.convert("nihao", InputContext())
    except API_ERRORS as e:
        print(f"  ✗ 预热失败：{describe_error(e)}", file=sys.stderr)
        sys.exit(1)

    rows = []
    for i, c in enumerate(cases, 1):
        ctx = c.context() if use_context else InputContext()
        try:
            r = conv.convert(c.raw, ctx)
        except API_ERRORS as e:
            rows.append({"case": c, "error": describe_error(e)})
            print(f"  [{i}/{len(cases)}] ✗ {c.raw}  →  错误：{describe_error(e)}")
            continue
        exact = r.text.strip() in c.expected
        loose_ok = loose(r.text) in {loose(e) for e in c.expected}
        rows.append({"case": c, "result": r, "exact": exact, "loose": loose_ok})
        mark = "✓" if exact else ("≈" if loose_ok else "✗")
        if verbose or not loose_ok:
            print(f"  [{i}/{len(cases)}] {mark} {c.raw}")
            print(f"        得到：{r.text}   ({r.latency_ms:.0f} ms)")
            if not exact:
                print(f"        期望：{' || '.join(c.expected)}")
            if r.fixes:
                print("        纠错：" + "，".join(f"{f['from']}→{f['to']}" for f in r.fixes))
        else:
            print(f"  [{i}/{len(cases)}] {mark} {r.text}   ({r.latency_ms:.0f} ms)")
    return summarize(rows)


def summarize(rows: list[dict]) -> dict:
    ok = [r for r in rows if "result" in r]
    lat = [r["result"].latency_ms for r in ok]
    n = len(rows)
    return {
        "n": n,
        "errors": n - len(ok),
        "exact": sum(r["exact"] for r in ok) / n if n else 0,
        "loose": sum(r["loose"] for r in ok) / n if n else 0,
        "p50": percentile(lat, 0.5),
        "p90": percentile(lat, 0.9),
        "max": max(lat) if lat else 0,
        "within_budget": sum(x <= LATENCY_BUDGET_MS for x in lat) / len(lat) if lat else 0,
        "avg_in": statistics.mean(r["result"].input_tokens + r["result"].cache_read_tokens
                                  + r["result"].cache_write_tokens for r in ok) if ok else 0,
        "avg_cached": statistics.mean(r["result"].cache_read_tokens for r in ok) if ok else 0,
        "avg_out": statistics.mean(r["result"].output_tokens for r in ok) if ok else 0,
        "rows": [
            {
                "raw": r["case"].raw, "expected": r["case"].expected,
                **({"error": r["error"]} if "error" in r else {
                    "text": r["result"].text, "fixes": r["result"].fixes,
                    "exact": r["exact"], "loose": r["loose"],
                    "latency_ms": round(r["result"].latency_ms),
                }),
            }
            for r in rows
        ],
    }


def _width(s: str) -> int:
    return sum(2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1 for ch in s)


def _cell(s: str, width: int, left: bool = False) -> str:
    gap = " " * max(width - _width(s), 0)
    return s + gap if left else gap + s


def print_table(results: list[tuple[str, dict]]) -> None:
    name_w = max([_width("配置")] + [_width(n) for n, _ in results]) + 2
    cols = [("完全一致", 10), ("内容正确", 10), ("p50", 9), ("p90", 9), ("最慢", 9), ("≤1秒", 7),
            ("输入/缓存/输出 tokens", 24)]
    head = _cell("配置", name_w, left=True) + "".join(_cell(h, w) for h, w in cols)
    print()
    print(head)
    print("-" * _width(head))
    for name, s in results:
        values = [f"{s['exact']:.0%}", f"{s['loose']:.0%}", f"{s['p50']:.0f}ms", f"{s['p90']:.0f}ms",
                  f"{s['max']:.0f}ms", f"{s['within_budget']:.0%}",
                  f"{s['avg_in']:.0f}/{s['avg_cached']:.0f}/{s['avg_out']:.0f}"]
        line = _cell(name, name_w, left=True) + "".join(_cell(v, w) for v, (_, w) in zip(values, cols))
        if s["errors"]:
            line += f"   （{s['errors']} 个请求出错）"
        print(line)
    print("\n完全一致：和期望结果一字不差；内容正确：忽略空格、标点和大小写后一致。")
    print("≤1秒：请求在 1 秒内返回的比例。输入 tokens 包含缓存命中的部分。")


def main() -> None:
    p = argparse.ArgumentParser(description="评估准确率和延迟")
    p.add_argument("--testset", type=Path, default=HERE / "testset.tsv")
    p.add_argument("--models", default=DEFAULT_MODEL, help="逗号分隔")
    p.add_argument("--effort", choices=EFFORT_CHOICES, help="GPT 默认 none，Claude 默认 low")
    p.add_argument("--punct", choices=list(PUNCT_MODES), default="auto",
                   help="auto 自动整理标点（默认）；comma / space / none 只用用户打的标点，分句空格分别变逗号、保留、去掉")
    p.add_argument("--terms-dir", type=Path, default=DEFAULT_TERMS_DIR)
    p.add_argument("--no-context", action="store_true", help="不带 App 和历史")
    p.add_argument("--ablate", action="store_true", help="有上下文、没上下文各跑一遍")
    p.add_argument("--limit", type=int, help="只跑前 N 条")
    p.add_argument("-v", "--verbose", action="store_true")
    p.add_argument("--save", type=Path, help="把详细结果存成 JSON")
    p.add_argument("--dry-run", action="store_true")
    args = p.parse_args()

    cases = load_cases(args.testset)[: args.limit]
    terms = load_terms_dir(args.terms_dir)
    if args.dry_run:
        with_ctx = sum(1 for c in cases if c.app or c.history)
        print(f"{len(cases)} 条用例（{with_ctx} 条带上下文），词表 {len(terms)} 个词，格式没问题。")
        return

    variants = [True, False] if args.ablate else [not args.no_context]
    results = []
    for model in [m.strip() for m in args.models.split(",") if m.strip()]:
        conv = Converter(model=model, effort=args.effort, punct=args.punct, terms=terms, max_retries=2)
        for use_ctx in variants:
            name = f"{model} · {'有上下文' if use_ctx else '无上下文'}"
            print(f"\n=== {name} · effort {conv.effort} ===")
            results.append((name, run(conv, cases, use_ctx, args.verbose)))

    print_table(results)
    if args.save:
        args.save.write_text(json.dumps(dict(results), ensure_ascii=False, indent=2), encoding="utf-8")
        print(f"详细结果已存到 {args.save}")


if __name__ == "__main__":
    main()
