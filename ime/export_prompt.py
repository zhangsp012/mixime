"""把原型 engine.py 里的提示词、输出格式和默认模型导出给输入法用。

提示词只在 prototype/engine.py 里维护一份；build.sh 每次编译都会重新导出，
所以调完提示词重新编译输入法就行，不用手动同步。

    python3 export_prompt.py <输出目录>
"""
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "prototype"))

from engine import DEFAULT_EFFORT, DEFAULT_MODEL, PUNCT_MODES, SYSTEM_TEMPLATE, TEXT_ONLY_SCHEMA  # noqa: E402

out = Path(sys.argv[1])
out.mkdir(parents=True, exist_ok=True)

clause_rule, punct_rule, punct_examples = PUNCT_MODES["auto"]
# {terms} 留给输入法在运行时填：词表会变，提示词模板不变
# 输入法里只要最终文字，不要纠错说明（fixes_spec 留空），输出 token 少一半左右
prompt = SYSTEM_TEMPLATE.format(clause_rule=clause_rule, punct_rule=punct_rule,
                                punct_examples=punct_examples, fixes_spec="", alt_spec="", seg_spec="", terms="{terms}")
(out / "system_prompt.txt").write_text(prompt, encoding="utf-8")
(out / "output_schema.json").write_text(json.dumps(TEXT_ONLY_SCHEMA, ensure_ascii=False), encoding="utf-8")
defaults = {
    "model": DEFAULT_MODEL,
    "effort": DEFAULT_EFFORT,
    "debounce_ms": 500,      # 停顿多久才请求模型：0.5 秒内按空格或 1 选了 Rime 的结果就不请求（用户 2026-11-28 定）
    "commit_wait_ms": 1500,  # 句子里有空格（中英混打）时，回车最多等模型多久；0 表示不等
    "timeout_s": 10,
    "context_before_chars": 200,  # 给模型看光标前多少字
    "context_after_chars": 80,    # 给模型看光标后多少字（句子中间插入时）
    "read_window_title": True,    # 读当前窗口的标题给模型（要辅助功能权限；用户 2026-11-28 定默认开）
}
(out / "defaults.json").write_text(json.dumps(defaults, ensure_ascii=False, indent=1), encoding="utf-8")
print(f"导出提示词（{len(prompt)} 字）和默认配置：{DEFAULT_MODEL}，effort {defaults['effort']}")
