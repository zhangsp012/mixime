#!/usr/bin/env python3
"""输入框里已经有前文、接着打下一句时，模型会不会把前文也写进结果（「抄前文」）。

    python3 echo_eval.py --model gpt-6-luna --effort low --reps 6

模拟真实情况：前文刚上屏，它也是输入历史的最后一条。改提示词或用户消息的格式之后跑一下。
2026-11-29：luna low 在原提示词下 9/36 抄前文，集中在前文以「，」结尾或没标点（话没说完）时；
用户消息里说明「已经在输入框里，不要重复」后 4/36。输入法里再由 Text.stripEchoedContext 确定性地去掉。
这里不做那一步：要看的是模型本身。
"""
import argparse
from concurrent.futures import ThreadPoolExecutor

from engine import Converter, InputContext
from terms import load_terms_dir

# 前文（光标前已有的字）、原始按键、期望。都是合成的句子，拼音片段不和 testset*.tsv 重复
CASES = [
    ("文件太大传不上去，你把网盘链接发我。", "wozijiquxiazai", "我自己去下载"),
    ("好的，那我们明天下午三点开会。", "nibiewangle", "你别忘了"),
    ("这个版本已经发布了，", "nikeyishishi", "你可以试试"),
    ("我刚才看了一下日志，", "meiyoubaocuo", "没有报错"),
    ("代码我已经提交了。", "bangwokankan", "帮我看看"),
    ("今天太累了", "xianshuile", "先睡了"),
]


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", default="gpt-6-luna")
    ap.add_argument("--effort")
    ap.add_argument("--reps", type=int, default=6)
    a = ap.parse_args()
    conv = Converter(a.model, a.effort, with_fixes=False, terms=load_terms_dir())

    def run(case):
        before, raw, want = case
        history = "收到，我看一下\n" + before.rstrip("，。")
        return case, conv.convert(raw, InputContext(app="Claude", history=history, before_cursor=before)).text

    jobs = [c for c in CASES for _ in range(a.reps)]
    echo = right = 0
    with ThreadPoolExecutor(6) as ex:
        for (before, raw, want), got in ex.map(run, jobs):
            copied = got.startswith(before[:3])
            ok = got.lstrip("，").rstrip("。！") == want
            echo += copied
            right += ok
            if not ok:
                print(("抄前文 " if copied else "其他错 ") + f"{raw} → {got}")
    print(f"{a.model} {conv.effort}: 抄前文 {echo}/{len(jobs)}，对 {right}/{len(jobs)}")


if __name__ == "__main__":
    main()
