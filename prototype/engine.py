"""转换 + 纠错引擎：把原始按键串连同上下文交给大模型，拿回最终文字。

上下文分三块，按"越稳定越靠前"排列，方便提示词缓存：
  1. system：规则 + 用户词表（一次会话内不变）
  2. 场景 + 最近输入历史（同一个对话里变化很慢）
  3. 输入框里光标前的文字 + 这次的原始按键（每次都变）

支持两个后端，按模型名自动选择：
  - gpt-*、o* 等  → OpenAI Responses API，读 OPENAI_API_KEY
  - claude-*      → Claude Messages API，读 ANTHROPIC_API_KEY
"""
from __future__ import annotations

import json
import os
import re
import time
from dataclasses import dataclass, field
from functools import cached_property

try:
    import openai
except ImportError:  # 只用 Claude 时可以不装
    openai = None
try:
    import anthropic
except ImportError:  # 只用 GPT 时可以不装
    anthropic = None

DEFAULT_MODEL = "gpt-6-luna"  # terra 的 1/10 价格；用户 2026-11-28 决定换成 luna
DEFAULT_EFFORT = "low"        # 输入法默认的推理深度：luna low 比 none 准约 2 个百分点，延迟不变（2026-11-28 实测）
FALLBACK_BETA = "server-side-fallback-2026-07-01"
EFFORT_CHOICES = ["none", "minimal", "low", "medium", "high"]

# —— Claude ——
# 每个模型的请求参数，都按"尽量快"来调。
#   effort:    思考深度，越低越快
#   thinking:  None 表示不传（Opus 5.5 无法关闭思考，只能靠 effort 压低）
#   fallbacks: 被安全分类器误拒时，服务端自动换模型重试（Haiku 5.5 不支持）
MODEL_PROFILES: dict[str, dict] = {
    "claude-opus-5-5": {"effort": "low", "thinking": None, "fallbacks": True},
    "claude-sonnet-5-5": {"effort": "low", "thinking": {"type": "between_tools"}, "fallbacks": True},
    "claude-haiku-5-5": {"effort": "low", "thinking": {"type": "disabled"}, "fallbacks": False},
}
UNKNOWN_MODEL_PROFILE = {"effort": "low", "thinking": None, "fallbacks": False}


def is_claude(model: str) -> bool:
    return model.startswith("claude")


def missing_key(model: str) -> str | None:
    """这个模型对应的 API key 没设置时，返回应该设置的环境变量名。
    Claude 不预先检查：除了环境变量，Claude 的 SDK 还会用 `ant auth login` 登录后存下的凭证（不需要 key），
    两样都没有时由 SDK 报认证错误。"""
    if is_claude(model):
        return None
    return None if os.environ.get("OPENAI_API_KEY") else "OPENAI_API_KEY"


def default_openai_effort(model: str) -> str | None:
    """GPT 推理模型默认不推理（none），延迟最低；老的非推理模型不传这个参数。"""
    if model.startswith(("gpt-4", "gpt-3", "chatgpt-")):
        return None
    if model in ("gpt-5", "gpt-5-mini", "gpt-5-nano") or model.startswith("gpt-5-") or model.startswith("o"):
        return "minimal" if model.startswith("gpt-5") else "low"
    return "none"

# 标点模式：(第 5 条最后一项, 第 6 条, 额外示例)
_KEEP_PUNCT = "标点：不补用户没打的标点（第 5 条允许的除外）。原始串里本来就有的标点照搬，中文语境下换成中文标点。"
PUNCT_MODES: dict[str, tuple[str, str, str]] = {
    # 默认：替用户整理标点，用户不用自己打
    "auto": (
        "分句之间不留空格，用标点隔开（见第 6 条）",
        "标点由你来整理，用户自己打了的照搬（中文语境下换成中文标点），没打的按下面补上：\n"
        "   - 分句之间的停顿加「，」；几个并列的词之间加「、」\n"
        "   - 问句末尾加「？」，明显的感叹加「！」\n"
        "   - 句末句号看场景：聊天类 App（微信、QQ、Slack、iMessage、Telegram 等）和场景未知时，句末不加「。」；"
        "邮件、文档、笔记等正式写作的场景，句末加「。」\n"
        "   - 只加标点，不要为了加标点增删字词",
        "- 场景未知：<raw>haodemingtianjian</raw> → 好的，明天见\n"
        "- 场景是微信：<raw>nichifanlema</raw> → 你吃饭了吗？\n"
        "- 场景是微信：<raw>pingguoxiangjiaoputaodoumaile</raw> → 苹果、香蕉、葡萄都买了\n"
        "- 场景是邮件：<raw>fujianshizuixindebaogao qingchayue</raw> → 附件是最新的报告，请查阅。\n",
    ),
    "comma": ("如果某个空格明显是在分隔两个分句（说话的停顿处），改成中文逗号「，」", _KEEP_PUNCT, ""),
    "space": ("如果某个空格明显是在分隔两个分句（说话的停顿处），保留为一个空格", _KEEP_PUNCT, ""),
    "none": ("分句之间也不留空格", _KEEP_PUNCT, ""),
}

# 原版提示词（2026-11-28 v9 之前一直用它）。默认已经换成下面的精简版；--full-prompt 还能用它对照
SYSTEM_TEMPLATE_FULL = """你是一个中英混合输入法的"整句转换 + 自动纠错"引擎。

用户不切换中英文，直接在键盘上把整句话敲成一串字母。你收到的 <raw> 就是这串原始按键，里面混着：
- 不带声调的全拼拼音，通常整词甚至整句连着打，偶尔用空格隔开；ü 写作 v（lv = 绿）
- 用户自己打的标点（逗号、问号等）
- 原样的英文单词、产品名、缩写、数字
- 代码里的标识符：函数名、变量名、服务名、文件名、命令，用户常常全小写、不打下划线就连着敲
- 打错的字母：漏打、多打、相邻键误触、字母顺序颠倒

你的任务是输出用户真正想打的那句话。

规则：
1. 中英判断：结合整句意思，逐段判断是拼音还是英文。
   - 拼音转成汉字。英文保持英文，绝不翻译成中文，哪怕它有现成的中文说法（review 不要写成「审查」，share 不要写成「分享」）
   - 拼不成完整拼音的片段（例如 html、css）一定是英文
   - 有些片段既是拼音又是英文单词（women、he、men、long、pin、fan），按整句意思决定。比如「women xiawu qu」里的 women 是「我们」
   - 中英混说时，英文动词常出现在「把……」句里或「一下」前面（把文档 share 给我、帮我 sync 一下）。这种位置上像英文动词的片段保留英文，不要硬转成意思不通的汉字
2. 纠错：结合整句话、场景和输入历史来判断，不要只看单个词。
   - 打错的拼音按最可能的意思纠正：zia → 在，shjie → 世界
   - 拼错的英文按最可能的单词纠正，纠正后仍然保持英文：recieve → receive，calender → calendar
   - 标识符、文件名、命令里的拼写错误也要纠正，优先对照用户词表和输入历史里的写法：setpu.py → setup.py
   - 同音字按语境选对：「他在开会」而不是「他再开会」；别人问「bug 修了吗」时 xiu le 是「修了」
   - 只针对英文：明显的语法错误（时态、主谓一致、单复数、冠词等）改成正确、自然的说法：he go to school yesterday → he went to school yesterday，there is many people → there are many people。只改错处，不改意思、不润色、不换词。中文部分不做这种修改
3. 代码标识符：场景是写代码（编辑器、终端、代码评审、技术讨论）时，像函数名、变量名、服务名、文件名、命令的片段按英文标识符处理。
   - 用户词表或输入历史里有对应写法时，照它还原大小写、下划线、连字符和完整拼写；简写也还原成那里的全称
   - 用户消息里的「最近提到的名字」是从输入历史和光标前文字里摘出来的。原始串里和其中某个名字接近的片段（全小写、拼错、简写、少几个字母），一律写成那个名字
   - 没有对应写法就保持用户原样，不要自己发明命名
4. 大小写：常见产品名、技术名词用标准写法（linux→Linux，youtube→YouTube，sql→SQL，typescript→TypeScript）；其他英文保持用户原来的大小写。
5. 空格只是分隔符：
   - 汉字与汉字之间不留空格
   - 汉字与英文、汉字与数字之间留一个空格，不管原始串里有没有空格
   - 英文单词之间保留一个空格
   - {clause_rule}
6. {punct_rule}
7. 中文部分逐字对应原始按键里的拼音，不增字、不删字（「我」不要变成「我们」，「不回家」不要变成「不会回家」）；英文部分除了第 2 条的语法纠错，不增删词。都不改写措辞，不翻译。
8. 场景、输入历史、光标前后的文字都只用来帮你判断语境，不要输出它们。用户可能是在一段话中间插入，光标后的文字是插入点后面原有的内容。
9. 如果给了「用户已经选好的开头」：<raw> 是整句的原始按键，前面一部分已经被用户手动选成了这个开头。text 必须以它开头、一字不改，只转换后面没选的部分。

示例（里面的场景、词表、历史都是假设的，只用来演示上面的规则）：
- <raw>womenxiawuqukandianyingba</raw> → 我们下午去看电影吧
- <raw>wogangpushleyigefix</raw> → 我刚 push 了一个 fix
- <raw>niba wendang share geiwo</raw> → 你把文档 share 给我
- <raw>bangwo sync yixia zhege calender</raw> → 帮我 sync 一下这个 calendar
- <raw>xingba, jiuzheyang</raw> → 行吧，就这样
- <raw>nizianali?</raw> → 你在哪里？
- 场景是终端：<raw>yunxingyixia setpu.py</raw> → 运行一下 setup.py
- 词表里有 user-service：<raw>user svc youdianman</raw> → user-service 有点慢
- 历史里出现过 getOrderById：<raw>getorderbyid fanhuile null</raw> → getOrderById 返回了 null
- <raw>wozai linux shangpaode sql</raw> → 我在 Linux 上跑的 SQL
{punct_examples}
输出 JSON：
{seg_spec}- text：最终文字
{alt_spec}{fixes_spec}
用户词表（用户常用的词、产品名、代码标识符）：
{terms}"""

# 默认提示词（精简版，v15 起）。和原版规则一条不少，措辞压短、示例从 10 条减到 5 条，读取的 token 少约 29%；
# luna、terra、Sonnet 在三组测试上都没测出退步（结论见 docs/DEVELOPMENT.md）。
# 给 GPT 用时整份要保持在 1024 token 以上，不然不走缓存，反而更贵
SYSTEM_TEMPLATE = """你是中英混合输入法的整句转换和纠错引擎。<raw> 是用户不切换中英文、直接敲出的整串按键：不带声调的全拼拼音（常整词整句连着打，偶尔用空格隔开，ü 写作 v）、用户自己打的标点、原样的英文和数字、代码标识符（常全小写连着打），可能有漏打、多打、误触、颠倒的字母。输出用户真正想打的那句话。

规则：
1. 看整句意思逐段判断拼音还是英文。拼音转汉字；英文保持英文，绝不翻译（review、share 不要译成中文）。拼不成拼音的片段（html、css）是英文。women、he、long、pin、fan 这类两可的按语境定（women xiawu qu 是「我们下午去」）。「把……」句里和「一下」前面像英文动词的片段保留英文（把文档 share 给我、帮我 sync 一下）。
2. 纠错看整句、场景和输入历史：打错的拼音按最可能的意思改（zia → 在）；拼错的英文改成正确的英文（recieve → receive）；标识符、文件名、命令的拼写也要改，优先照用户词表和历史里的写法（setpu.py → setup.py）；同音字按语境选（「他在开会」不是「他再开会」）。只对英文：明显的语法错误（时态、主谓一致、单复数、冠词）改对，只改错处，不润色；中文不做这种修改。
3. 写代码的场景（编辑器、终端、代码评审、技术讨论）里，像函数名、变量名、服务名、文件名、命令的片段按英文标识符处理：用户词表、输入历史或用户消息里「最近提到的名字」有对应写法时，照它还原大小写、下划线、连字符和全称，原始串里接近的片段（全小写、拼错、简写）一律写成那个名字；没有就保持原样，不要自己发明命名。
4. 常见产品名、技术名词用标准写法（linux → Linux，sql → SQL，youtube → YouTube），其他英文保持用户的大小写。
5. 空格：汉字之间不留；汉字与英文、汉字与数字之间留一个，不管原始串里有没有；英文单词之间留一个；{clause_rule}
6. {punct_rule}
7. 中文逐字对应拼音，不增字、不删字（「我」不要变成「我们」，「不回家」不要变成「不会回家」）；英文除了第 2 条的语法纠错，不增删词。不改写措辞，不翻译。
8. 场景、输入历史、光标前后的文字只用来判断语境，不要输出。光标后的文字是插入点后面原有的内容。
9. 给了「用户已经选好的开头」时：text 必须以它开头、一字不改，只转换后面没选的部分。

示例（场景、词表、历史都是假设的）：
- <raw>womenxiawuqukandianyingba</raw> → 我们下午去看电影吧
- <raw>wogangpushleyigefix</raw> → 我刚 push 了一个 fix
- <raw>bangwo sync yixia zhege calender</raw> → 帮我 sync 一下这个 calendar
- 场景是终端：<raw>yunxingyixia setpu.py</raw> → 运行一下 setup.py
- 词表里有 user-service：<raw>user svc youdianman</raw> → user-service 有点慢
{punct_examples}
输出 JSON：
{seg_spec}- text：最终文字
{alt_spec}{fixes_spec}
用户词表（常用词、产品名、代码标识符）：
{terms}"""

OUTPUT_SCHEMA = {
    "type": "object",
    "properties": {
        "text": {"type": "string"},
        "fixes": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {"from": {"type": "string"}, "to": {"type": "string"}},
                "required": ["from", "to"],
                "additionalProperties": False,
            },
        },
    },
    "required": ["text", "fixes"],
    "additionalProperties": False,
}

# 输入法用：只要最终文字，不要纠错说明（候选条上不显示它，省掉一半左右的输出 token）
TEXT_ONLY_SCHEMA = {
    "type": "object",
    "properties": {"text": {"type": "string"}},
    "required": ["text"],
    "additionalProperties": False,
}
# 实验：模型不确定时给第二种理解（2026-11-28 测过：luna 上不划算，默认关）
ALT_SPEC = "- alt：如果这句话还有另一种也说得通的理解（同音词、他/她、英文缩写和拼音都说得通、切分不同等），按同样的规则给出第二可能的整句；很确定只有一种理解就给空字符串\n"


# 实验：先写拼音再写字（--segfirst）。让模型先把原始按键切成音节、纠正拼写，再逐个音节写汉字，
# 用几十个输出 token 换「多字、少字、切错拼音」这类错误。pinyin 放在 text 前面，模型先写它
SEG_SPEC = ("- pinyin：先写这一项。把 <raw> 按你的理解切开：中文部分一个音节一个音节用空格隔开，"
            "打错的拼音写成你认为正确的拼音，漏打的字母补上；英文、数字、标点原样保留。"
            "例如 <raw>zuotainwomenqulekafeiguan</raw> 的 pinyin 是「zuo tian wo men qu le ka fei guan」。"
            "text 里中文的字数要和这里中文音节的个数一样\n")


def with_seg_field(schema: dict) -> dict:
    """pinyin 放在最前面：结构化输出按 schema 的顺序写，模型先切拼音再写 text"""
    s = {**schema, "properties": {"pinyin": {"type": "string"}, **schema["properties"]}}
    s["required"] = ["pinyin"] + list(schema["required"])
    return s


def with_alt_field(schema: dict) -> dict:
    s = {**schema, "properties": {**schema["properties"], "alt": {"type": "string"}}}
    s["required"] = list(schema["required"]) + ["alt"]
    return s


FIXES_SPEC = "- fixes：只列出你纠正的打字错误（拼错的拼音、拼错的英文、选错的同音字）。from 是原始片段，to 是纠正后的结果。正常的拼音转汉字、英文原样保留都不算纠错，不要列。没有纠错就给空数组。\n"


@dataclass
class InputContext:
    """一次转换能用上的上下文。输入法里这些都由前端在本机收集。"""
    app: str = ""            # 当前 App，比如 "微信"、"VS Code"
    window: str = ""         # 窗口标题，比如 "orders-service — handler.go"
    history: str = ""        # 本地保存的最近输入记录
    before_cursor: str = ""  # 输入框里光标前已有的文字
    confirmed: str = ""      # 这一句里用户已经手动选好的开头（输入法里先选了几个词）
    after_cursor: str = ""   # 输入框里光标后已有的文字（在一段话中间插入时）
    syllables: str = ""      # 本地输入法（Rime）对原始按键的音节切分，| 是用户打的空格（实验，负收益）
    rime_top: str = ""       # 本地输入法（Rime）按词库给的整句首选。输入法只发给强模型（terra、Sonnet），luna 会被带偏

    def scene(self) -> str:
        parts = [p for p in (self.app, self.window) if p]
        return " · ".join(parts) if parts else "（未知）"


_CJK = "[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]"
_ALNUM = "[A-Za-z0-9]"
_CJK_THEN_ALNUM = re.compile(f"({_CJK})({_ALNUM})")
_ALNUM_THEN_CJK = re.compile(f"({_ALNUM})({_CJK})")


_NAME_RE = re.compile(r"[A-Za-z][A-Za-z0-9]*(?:[._\-][A-Za-z0-9]+)+|[a-z][a-z0-9]*[A-Z][A-Za-z0-9]*")


def recent_names(*texts: str, limit: int = 30) -> list[str]:
    """从历史和光标前文字里摘出像标识符的名字：带连字符、下划线、点，或者驼峰（orders-service、deploy.sh、getUserById）。"""
    seen: dict[str, None] = {}
    for t in texts:
        for m in _NAME_RE.findall(t or ""):
            seen.setdefault(m, None)
    return list(seen)[-limit:]


def tidy_spacing(text: str) -> str:
    """汉字和英文、数字之间补一个空格（规则 5）。确定性的排版交给代码，不靠模型记。"""
    text = _CJK_THEN_ALNUM.sub(r"\1 \2", text)
    return _ALNUM_THEN_CJK.sub(r"\1 \2", text)


class ConversionError(Exception):
    """大模型没有给出可用结果。输入法里遇到它就用本地 Rime 的结果。"""


@dataclass
class Result:
    text: str
    alt: str = ""  # 模型不确定时给的第二种理解；很确定时为空
    pinyin: str = ""  # --segfirst 时模型先写的拼音切分
    fixes: list[dict] = field(default_factory=list)
    latency_ms: float = 0.0
    model: str = ""
    input_tokens: int = 0
    cache_read_tokens: int = 0
    cache_write_tokens: int = 0
    output_tokens: int = 0


@dataclass
class Reply:
    """后端返回的原始结果（JSON 文本 + 用量）。"""
    text: str
    model: str
    input_tokens: int = 0        # 没命中缓存的输入
    cache_read_tokens: int = 0
    cache_write_tokens: int = 0
    output_tokens: int = 0


class ClaudeBackend:
    schema: dict = OUTPUT_SCHEMA  # Converter 会按 with_fixes 覆盖

    def __init__(self, model: str, effort: str | None, timeout: float, max_retries: int):
        if anthropic is None:
            raise RuntimeError("没装 Claude SDK：pip install anthropic")
        self.model = model
        self.profile = MODEL_PROFILES.get(model, UNKNOWN_MODEL_PROFILE)
        if effort in ("none", "minimal"):
            raise ValueError("Claude 的 effort 只能是 low / medium / high")
        self.effort = effort or self.profile["effort"]
        self.thinking = self.profile["thinking"]
        self._client_args = {"timeout": timeout, "max_retries": max_retries}

    def set_thinking(self, mode: str) -> None:
        """实验用：adaptive 打开思考（深度由 effort 控制）；off 用这个模型默认的关思考写法。"""
        self.thinking = {"type": "adaptive"} if mode == "adaptive" else self.profile["thinking"]

    @cached_property
    def client(self):  # 真正发请求时才创建，--dry-run 不需要 key
        return anthropic.Anthropic(**self._client_args)

    def build_request(self, system: str, slow: str, fast: str) -> dict:
        req: dict = {
            "model": self.model,
            "max_tokens": 8192 if self.thinking == {"type": "adaptive"} else 2048,  # 思考也算在 max_tokens 里
            "system": [{"type": "text", "text": system, "cache_control": {"type": "ephemeral"}}],
            "messages": [{
                "role": "user",
                "content": [
                    {"type": "text", "text": slow, "cache_control": {"type": "ephemeral"}},
                    {"type": "text", "text": fast},
                ],
            }],
            "output_config": {
                "effort": self.effort,
                "format": {"type": "json_schema", "schema": self.schema},
            },
        }
        if self.thinking is not None:
            req["thinking"] = self.thinking
        if self.profile["fallbacks"]:
            req["betas"] = [FALLBACK_BETA]
            req["fallbacks"] = "default"
        return req

    def call(self, system: str, slow: str, fast: str) -> Reply:
        resp = self.client.beta.messages.create(**self.build_request(system, slow, fast))
        if resp.stop_reason == "refusal":
            category = resp.stop_details.category if resp.stop_details else None
            raise ConversionError(f"模型拒绝了这次请求（category={category}）")
        if resp.stop_reason == "max_tokens":
            raise ConversionError("输出被 max_tokens 截断")
        block = next((b for b in resp.content if b.type == "text"), None)
        if block is None:
            raise ConversionError("响应里没有文本")
        u = resp.usage
        return Reply(text=block.text, model=resp.model, input_tokens=u.input_tokens,
                     cache_read_tokens=u.cache_read_input_tokens or 0,
                     cache_write_tokens=u.cache_creation_input_tokens or 0,
                     output_tokens=u.output_tokens)


class OpenAIBackend:
    schema: dict = OUTPUT_SCHEMA  # Converter 会按 with_fixes 覆盖

    def __init__(self, model: str, effort: str | None, timeout: float, max_retries: int):
        if openai is None:
            raise RuntimeError("没装 OpenAI SDK：pip install openai")
        self.model = model
        self.effort = effort or default_openai_effort(model)
        self._client_args = {"timeout": timeout, "max_retries": max_retries}

    @cached_property
    def client(self):  # 真正发请求时才创建，--dry-run 不需要 key
        return openai.OpenAI(**self._client_args)

    def build_request(self, system: str, slow: str, fast: str) -> dict:
        req: dict = {
            "model": self.model,
            "instructions": system,
            "input": [{
                "role": "user",
                "content": [
                    {"type": "input_text", "text": slow},
                    {"type": "input_text", "text": fast},
                ],
            }],
            "text": {"format": {"type": "json_schema", "name": "mixime_result",
                                "schema": self.schema, "strict": True}},
            "max_output_tokens": 2048,
            "store": False,                 # 不在 OpenAI 那边保存这次对话
            "prompt_cache_key": "mixime",   # 让请求尽量落到同一份缓存上
        }
        if self.effort:
            req["reasoning"] = {"effort": self.effort}
        return req

    def call(self, system: str, slow: str, fast: str) -> Reply:
        resp = self.client.responses.create(**self.build_request(system, slow, fast))
        if resp.status == "incomplete":
            reason = resp.incomplete_details.reason if resp.incomplete_details else None
            raise ConversionError(f"输出不完整（{reason}）")
        for item in resp.output:
            if item.type == "message":
                for part in item.content:
                    if part.type == "refusal":
                        raise ConversionError(f"模型拒绝了这次请求：{part.refusal}")
        if not resp.output_text:
            raise ConversionError("响应里没有文本")
        u = resp.usage
        cached = u.input_tokens_details.cached_tokens if u and u.input_tokens_details else 0
        written = (u.input_tokens_details.cache_write_tokens or 0) if u and u.input_tokens_details else 0
        return Reply(text=resp.output_text, model=resp.model,
                     input_tokens=(u.input_tokens - cached - written) if u else 0,
                     cache_read_tokens=cached, cache_write_tokens=written,
                     output_tokens=u.output_tokens if u else 0)


class Converter:
    def __init__(
        self,
        model: str = DEFAULT_MODEL,
        effort: str | None = None,
        punct: str = "auto",
        terms: list[str] | None = None,
        timeout: float = 10.0,
        max_retries: int = 1,
        with_fixes: bool = True,
        with_alt: bool = False,
        thinking: str | None = None,
        segfirst: bool = False,
        full_prompt: bool = False,
    ):
        """with_fixes=False：模型只输出 text，不列纠错说明（输入法里用，更便宜也更快）。"""
        if punct not in PUNCT_MODES:
            raise ValueError(f"punct 只能是 {', '.join(PUNCT_MODES)}")
        backend_cls = ClaudeBackend if is_claude(model) else OpenAIBackend
        self.backend = backend_cls(model, effort, timeout, max_retries)
        if thinking:  # 只对 Claude 有用：adaptive / off（实验用，默认按 MODEL_PROFILES）
            if not is_claude(model):
                raise ValueError("--thinking 只用于 Claude 模型；GPT 用 effort 控制推理")
            self.backend.set_thinking(thinking)
        schema = OUTPUT_SCHEMA if with_fixes else TEXT_ONLY_SCHEMA
        schema = with_alt_field(schema) if with_alt else schema
        self.backend.schema = with_seg_field(schema) if segfirst else schema
        self.model = model
        self.effort = self.backend.effort
        self.system = (SYSTEM_TEMPLATE_FULL if full_prompt else SYSTEM_TEMPLATE).format(
            clause_rule=PUNCT_MODES[punct][0],
            punct_rule=PUNCT_MODES[punct][1],
            punct_examples=PUNCT_MODES[punct][2],
            fixes_spec=FIXES_SPEC if with_fixes else "",
            alt_spec=ALT_SPEC if with_alt else "",
            seg_spec=SEG_SPEC if segfirst else "",
            terms="\n".join(terms) if terms else "（无）",
        )

    @staticmethod
    def blocks(raw: str, ctx: InputContext | None) -> tuple[str, str]:
        ctx = ctx or InputContext()
        names = recent_names(ctx.window, ctx.history, ctx.before_cursor)
        slow = (
            f"场景：{ctx.scene()}\n\n"
            f"最近的输入记录（按时间顺序，越往后越新）：\n{ctx.history.strip() or '（无）'}"
            + (f"\n\n最近提到的名字（拼写以这里为准）：{'、'.join(names)}" if names else "")
        )
        fast = (
            # 有前文时说清楚它已经在输入框里（2026-11-29：luna 把没说完的前文重写一遍，抄前文 9/36 → 4/36）。
            # 没有前文时和以前一字不差。系统提示词不动：改第 8 条、加示例都能做到 0/36，但 luna 的纠错跟着变差
            # （nikna…xiaoxi 6/6 → 0/6）。剩下的由输入法确定性地去掉（Text.stripEchoedContext）。改这里要同步改 ime/Sources/Engine.swift
            (f"输入框里光标前已有的文字（已经在输入框里，你的结果接在它后面，不要重复）：{ctx.before_cursor.strip()}\n\n"
             if ctx.before_cursor.strip() else "输入框里光标前已有的文字：（无）\n\n")
            + (f"输入框里光标后已有的文字（你的结果插在它前面，不要重复）：{ctx.after_cursor.strip()}\n\n" if ctx.after_cursor.strip() else "")
            + (f"用户已经选好的开头：{ctx.confirmed}\n\n" if ctx.confirmed else "")
            # 实验用（tune_eval.py --seg）：2026-11-28 测过，整体是负收益，输入法里没用
            + (f"拼音切分参考（本地输入法切的，| 是用户打的空格；可能切错，只供参考，每个音节都要有对应的字）：{ctx.syllables}\n\n"
               if ctx.syllables else "")
            # Rime 按词库拼出的整句首选（tune_eval.py --rimecand）：纯拼音时常常是对的，混英文、打错字时会错。
            # 输入法里只发给强模型（Settings.rimeHintModels），改这行要同步改 ime/Sources/Engine.swift 的 blocks
            + (f"本地输入法按词库给的首选（把所有字母都当拼音拼的，混英文或打错字时会错，只供参考）：{ctx.rime_top}\n\n"
               if ctx.rime_top else "")
            + f"<raw>{raw}</raw>"
        )
        return slow, fast

    def build_request(self, raw: str, ctx: InputContext | None = None) -> dict:
        return self.backend.build_request(self.system, *self.blocks(raw, ctx))

    def convert(self, raw: str, ctx: InputContext | None = None) -> Result:
        if key := missing_key(self.model):
            raise ConversionError(f"没设置 {key}（见 README「准备」第 3 步）")
        start = time.perf_counter()
        reply = self.backend.call(self.system, *self.blocks(raw, ctx))
        latency_ms = (time.perf_counter() - start) * 1000
        try:
            data = json.loads(reply.text)
        except json.JSONDecodeError as e:
            raise ConversionError(f"无法解析 JSON：{e}") from e
        return Result(
            text=tidy_spacing(data["text"]),
            alt=tidy_spacing(data.get("alt") or ""),
            pinyin=data.get("pinyin") or "",
            fixes=data.get("fixes", []),
            latency_ms=latency_ms,
            model=reply.model,
            input_tokens=reply.input_tokens,
            cache_read_tokens=reply.cache_read_tokens,
            cache_write_tokens=reply.cache_write_tokens,
            output_tokens=reply.output_tokens,
        )


_sdks = [m for m in (anthropic, openai) if m is not None]
API_ERRORS = tuple(
    [cls for m in _sdks for cls in (m.APIStatusError, m.APIConnectionError)] + [ConversionError]
)


def _is(e: Exception, name: str) -> bool:
    return any(isinstance(e, getattr(m, name)) for m in _sdks)


def describe_error(e: Exception) -> str:
    """把异常翻成一句人话。输入法里所有这些情况都静默退回本地结果。"""
    key = "OPENAI_API_KEY" if openai is not None and isinstance(e, openai.OpenAIError) else "ANTHROPIC_API_KEY"
    if _is(e, "AuthenticationError"):
        return f"API key 无效或没设置（export {key}=...）"
    if _is(e, "PermissionDeniedError"):
        return "API key 没有权限使用这个模型"
    if _is(e, "NotFoundError"):
        return "模型名不存在或无权使用（python3 mixime.py --list-models 看看账号里有哪些）"
    if _is(e, "RateLimitError"):
        code = getattr(e, "code", None)
        return "API 额度用完了" if code == "insufficient_quota" else "触发限流，稍后再试"
    if _is(e, "BadRequestError"):
        return f"请求参数有误：{e.message}（如果提到 reasoning / effort，试试 --effort low）"
    if _is(e, "APIStatusError"):
        return f"API 错误 {e.status_code}：{e.message}"
    if _is(e, "APITimeoutError"):
        return "请求超时"
    if _is(e, "APIConnectionError"):
        return "网络连接失败"
    return str(e)


def list_models() -> None:
    """列出两边账号里能用的模型（只列有 key 的那边）。"""
    if openai is not None and not missing_key("gpt"):
        ids = sorted(m.id for m in openai.OpenAI().models.list() if m.id.startswith(("gpt-", "o")))
        print("OpenAI：\n  " + "\n  ".join(ids))
    if anthropic is not None:
        try:
            ids = [m.id for m in anthropic.Anthropic().models.list()]
            print("Claude：\n  " + "\n  ".join(ids))
        except Exception as e:  # 没有 key、也没用 ant auth login 登录
            print(f"Claude：{describe_error(e)}")
