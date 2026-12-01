#!/usr/bin/env python3
"""调提示词用的重复评测：同一组测试并发跑几遍取平均，抵消模型每次输出不一样带来的波动。

    python3 tune_eval.py --model gpt-6-luna --tag v3-luna                # 默认跑 3 遍
    python3 tune_eval.py --model gpt-6-luna --effort low --tag v3-luna-low

两组测试：
  - testset.tsv（tune）：调提示词时看它的错题，错题会逐条打印
  - testset_holdout.tsv（holdout）：只打印总分，用来检查改动是不是只对 tune 那几句有效。
    不要照着它的错题改提示词（错题存在 JSON 里，需要时再看）
结果存到 results/tuning/<tag>.json。
"""
import argparse
import json
import statistics
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

PROTO = Path(__file__).resolve().parent

import re
import subprocess

from bench import load_cases, loose, percentile
from engine import API_ERRORS, Converter, InputContext, describe_error
from terms import load_terms_dir

SETS = {"tune": PROTO / "testset.tsv", "holdout": PROTO / "testset_holdout.tsv",
        "private": PROTO / "testset_private.tsv"}  # private：自己真实打过的句子，只在私人仓库里，--sets 里加上才跑
MIXIME = Path.home() / "Library/Input Methods/Mixime.app/Contents/MacOS/Mixime"
_seg_cache: dict[str, str] = {}


def rime_syllables(raw: str) -> str:
    """用装好的 Mixime 自带的 Rime 切分原始按键，和输入法里给模型的一样：
    空格交给 Rime 时是 '，标点不交给 Rime；结果里 ' 换成 |（用户打的空格）"""
    if raw not in _seg_cache:
        keys = re.sub(r"[^A-Za-z0-9' ]", "", raw).replace(" ", "'")
        out = subprocess.run([str(MIXIME), "--rime", keys], capture_output=True, text=True).stdout
        m = re.search(r"preedit=(.*) selStart=", out)
        _seg_cache[raw] = m.group(1).replace("'", " | ") if m else ""
    return _seg_cache[raw]


_top_cache: dict[str, str] = {}


def rime_top(raw: str) -> str:
    """装好的 Mixime 自带的 Rime 给的整句首选（和输入法里一样：空格交给 Rime 时是 '，标点不交给 Rime）"""
    if raw not in _top_cache:
        keys = re.sub(r"[^A-Za-z0-9' ]", "", raw).replace(" ", "'")
        out = subprocess.run([str(MIXIME), "--rime", keys], capture_output=True, text=True).stdout
        m = re.search(r"^  1\. (.*)$", out, re.M)
        _top_cache[raw] = m.group(1).strip() if m else ""
    return _top_cache[raw]


def one(conv, c, seg=False, rimecand=False):
    ctx = c.context()
    if seg:
        ctx.syllables = rime_syllables(c.raw)
    if rimecand:
        ctx.rime_top = rime_top(c.raw)
    try:
        r = conv.convert(c.raw, ctx)
    except API_ERRORS as e:
        return {"raw": c.raw, "error": describe_error(e)}
    expected_loose = {loose(e) for e in c.expected}
    return {"raw": c.raw, "text": r.text, "alt": r.alt, "pinyin": r.pinyin, "exact": r.text.strip() in c.expected,
            "loose": loose(r.text) in expected_loose,
            "top2": loose(r.text) in expected_loose or (bool(r.alt) and loose(r.alt) in expected_loose),
            "ms": r.latency_ms, "in": r.input_tokens + r.cache_read_tokens + r.cache_write_tokens,
            "cached": r.cache_read_tokens, "out": r.output_tokens}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True)
    ap.add_argument("--effort")
    ap.add_argument("--reps", type=int, default=3)
    ap.add_argument("--workers", type=int, default=6)
    ap.add_argument("--tag", required=True)
    ap.add_argument("--sets", default="tune,holdout")
    ap.add_argument("--no-fixes", action="store_true", help="模型只输出 text，和输入法里一样")
    ap.add_argument("--seg", action="store_true", help="带上 Rime 的拼音切分参考（实验，默认不用）")
    ap.add_argument("--alt", action="store_true", help="让模型不确定时给第二种理解（实验，默认不用）")
    ap.add_argument("--thinking", choices=["adaptive", "off"], help="Claude 是否思考（默认按 engine.MODEL_PROFILES，都是关）")
    ap.add_argument("--timeout", type=float, default=10.0)
    ap.add_argument("--segfirst", action="store_true", help="先写拼音再写字（实验）")
    ap.add_argument("--rimecand", action="store_true", help="带上 Rime 的整句首选当参考（实验）")
    ap.add_argument("--full-prompt", action="store_true", help="用原版（未精简）提示词对照")
    a = ap.parse_args()

    conv = Converter(model=a.model, effort=a.effort, terms=load_terms_dir(), max_retries=2,
                     with_fixes=not a.no_fixes, with_alt=a.alt, thinking=a.thinking, timeout=a.timeout,
                     segfirst=a.segfirst, full_prompt=a.full_prompt)
    conv.convert("nihao", InputContext())  # warm-up
    out = {"model": a.model, "effort": conv.effort, "thinking": a.thinking, "segfirst": a.segfirst,
           "rimecand": a.rimecand, "compact": not a.full_prompt,
           "tag": a.tag, "sets": {}}
    for set_name in a.sets.split(","):
        cases = load_cases(SETS[set_name])
        reps = []
        with ThreadPoolExecutor(a.workers) as ex:
            for _ in range(a.reps):
                reps.append(list(ex.map(lambda c: one(conv, c, a.seg, a.rimecand), cases)))
        n = len(cases)
        exact = [sum(r.get("exact", False) for r in rep) / n for rep in reps]
        lz = [sum(r.get("loose", False) for r in rep) / n for rep in reps]
        top2 = [sum(r.get("top2", False) for r in rep) / n for rep in reps]
        alt_rate = statistics.mean(1 if r.get("alt") else 0 for rep in reps for r in rep if "text" in r)
        lat = [r["ms"] for rep in reps for r in rep if "ms" in r]
        errs = sum("error" in r for rep in reps for r in rep)
        per_case = []
        for i, c in enumerate(cases):
            rows = [rep[i] for rep in reps]
            per_case.append({"raw": c.raw, "expected": c.expected,
                             "exact_n": sum(r.get("exact", False) for r in rows),
                             "loose_n": sum(r.get("loose", False) for r in rows),
                             "outputs": [r.get("text", r.get("error")) for r in rows],
                             "alts": [r.get("alt", "") for r in rows],
                             "pinyins": [r.get("pinyin", "") for r in rows]})
        s = {"n": n, "reps": a.reps, "exact_mean": statistics.mean(exact), "exact_runs": exact,
             "top2_mean": statistics.mean(top2), "alt_rate": alt_rate,
             "loose_mean": statistics.mean(lz), "loose_runs": lz,
             "p50": percentile(lat, .5), "p90": percentile(lat, .9), "errors": errs,
             "avg_in": statistics.mean(r["in"] for rep in reps for r in rep if "in" in r),
             "avg_cached": statistics.mean(r["cached"] for rep in reps for r in rep if "in" in r),
             "avg_out": statistics.mean(r["out"] for rep in reps for r in rep if "out" in r),
             "per_case": per_case}
        out["sets"][set_name] = s
        print(f"[{a.tag}] {set_name:8} exact {s['exact_mean']:.0%} {[round(x, 2) for x in exact]}  "
              f"loose {s['loose_mean']:.0%} {[round(x, 2) for x in lz]}  "
              f"top2 {s['top2_mean']:.0%} (alt given {s['alt_rate']:.0%})  "
              f"p50 {s['p50']:.0f}ms p90 {s['p90']:.0f}ms  in {s['avg_in']:.0f} cached {s['avg_cached']:.0f} out {s['avg_out']:.0f}"
              + (f"  errors {errs}" if errs else ""))
        if set_name in ("tune", "private"):  # 留出集只看总分
            for pc in per_case:
                if pc["exact_n"] < a.reps:
                    outs = " | ".join(sorted(set(o or "" for o in pc["outputs"])))
                    alts = sorted(set(a for a in pc.get("alts", []) if a))
                    if alts: outs += "   [alt: " + " | ".join(alts) + "]"
                    print(f"    exact {pc['exact_n']}/{a.reps} loose {pc['loose_n']}/{a.reps}  {pc['raw']}  ->  {outs}")
    dest = PROTO / "results" / "tuning"
    dest.mkdir(parents=True, exist_ok=True)
    (dest / f"{a.tag}.json").write_text(json.dumps(out, ensure_ascii=False, indent=1), encoding="utf-8")


if __name__ == "__main__":
    main()
