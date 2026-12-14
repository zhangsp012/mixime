# Mixime 输入法（雾凇拼音 + 大模型）

一个独立的 macOS 输入法，不依赖鼠须管、不需要 Xcode。底子是 Rime 引擎 + 雾凇拼音词库，打字体验和普通输入法一样；
区别是**第 1 个候选由大模型优化**：停顿一下，它会换成大模型结合上下文纠正过的整句（带 AI 标记）。

安装、按键和菜单的用法见[根目录的 README](../README.md)；编译、调试和踩过的坑见 [docs/DEVELOPMENT.md](../docs/DEVELOPMENT.md)。
这里记录可以改的设置和数据存放位置。

## 设置

菜单里的选择存在 `~/.mixime/config.json`，也可以直接编辑（默认值来自 `prototype/engine.py`，编译时导出）：

```json
{"model": "gpt-6-luna", "effort": "low", "ai_enabled": true, "debounce_ms": 500, "commit_wait_ms": 1500,
 "daily_budget_usd": 0.1, "context_before_chars": 200, "context_after_chars": 80, "read_window_title": true, "shift_toggles_ascii": false,
 "provider": "openai"}
```

- `debounce_ms`：停顿多久才请求模型
- `commit_wait_ms`：句子里有空格时回车最多等模型多久，0 表示不等
- `daily_budget_usd`：每日估算花费上限（默认 $0.10），到了当天暂停 AI 候选。luna low 每次约 $0.000045，一天 1000 次约 4.5 美分
- `effort`：luna 默认 `low`（比 `none` 准约 2 个百分点，延迟不变）
- `"model": "auto"`（菜单里的「自动」）：原始字母 ≥ `auto_long_letters`（默认 24，约 8 个字）用 terra，否则 luna low；当天花费过了上限的 70% 就全部用 luna。按 2026-11-28 晚的使用量估算，一天 5～10 美分
- `launch_at_login`：登录时就启动 Mixime（「系统设置 → 通用 → 登录项」里能看到），默认开。macOS 要等第一次用到才启动第三方输入法，刚登录时电脑忙，可能要等一两分钟才能打字
- `read_window_title`：读当前窗口的标题（会话名、文件名）给模型，默认开。要辅助功能权限，见下面「数据」
- `rime_hint_models`：发给这些模型（按前缀匹配）时，请求里带上 Rime 的整句首选当参考，默认 `["gpt-6.1-terra", "claude-sonnet", "claude-opus"]`。强模型会挑着用（terra 在难句上 58% → 100%）；luna 会照抄 Rime 的错，所以默认不给它
- `context_before_chars` / `context_after_chars`：给模型看光标前、后多少字。光标后只在一段话中间插入时才有，最坏情况每次多约 100 个 token（luna 约 0.001 美分）
- `frequent_terms_max` / `frequent_terms_min_count`：提示词词表里的「历史高频词」，最多放几个（默认 80，0 表示不放）、至少出现几次（默认 3）。统计时去掉 the、you、can 这类常用英文词（`Store.swift` 的 `TermCounter.commonEnglish`），大小写合并后计数（Figma / figma 算一个，用最常见的写法）。日志里只记个数（`terms: … from history`）
- `filter_terms_with_model`：每天最多一次，把还没判过的历史高频词（只发词，不发句子，一次最多 300 个）交给当前的模型服务（自动档用 luna），留下产品名、人名、标识符、术语，去掉模型本来就认识的普通英文词（issue、review、build……）。默认开，和上面写死的常用词表一起用。判断存在 `~/.mixime/term_filter.json`（权限 600，`true` 留、`false` 不留），判过的词不再发，新词判之前先留着；想全部重判就删掉这个文件。花费记进用量（Opus 一次约 $0.005～0.02，luna 不到 $0.0001）；关了 AI 候选、到了每日上限时不筛，失败后一小时内不重试。日志：`terms filter: sent N, kept K`。`Mixime --filter-terms 词…` 用临时目录试一批词（`MIXIME_MODEL` 换模型）
- 手动换成别的模型时一起写 `effort`：`gpt-6.2-sol` 这类不支持 `"none"`，要写 `"low"`
- `"model": "claude-opus-5-5"`（菜单里的「Claude Opus」）：`claude-` 开头的模型发给 Claude 的 Messages API，用单独的 Claude key。请求和原型 `engine.py` 的 `ClaudeBackend` 一样：effort 默认 low（Claude 没有 none），Opus 5.5 的思考关不掉、不传 thinking，Sonnet 5.5 用 `between_tools` 关思考，Haiku 用 `disabled`；系统提示词和变化慢的那块标了缓存（5 分钟），被安全分类器误拒时服务端自动换模型重试（`fallbacks: "default"`，Haiku 不支持）。菜单里选 Opus 时，每日上限不到 $1 会自动调到 $1

模型只输出最终文字（`TEXT_ONLY_SCHEMA`），比带纠错说明少约 27% 的输出 token、快约 80 毫秒。

### 自定义模型服务（公司网关等）

在「设置」窗口的「模型服务」里填接口地址（例如 `https://gateway.example.com/v1`）、接口类型、模型名和 key，点「测试并使用」：它会真的转换一句 `nihao`，成功后才保存并切过去。菜单里可以随时切回 luna / terra / Claude Opus。对应的配置：

```json
{"provider": "custom", "custom_base_url": "https://gateway.example.com/v1", "custom_api_style": "chat",
 "custom_model": "some-model", "custom_effort": null, "custom_auth_header": "Authorization",
 "custom_price_input": 0.1, "custom_price_cached": 0.01, "custom_price_output": 0.5}
```

- `custom_api_style`：`chat`（Chat Completions，大多数网关、开源模型服务兼容）或 `responses`（OpenAI Responses）
- Chat 接口不支持 `json_schema` 输出格式时自动降级成 `json_object`、再降级成不限格式；`max_tokens` 不被接受时自动换成 `max_completion_tokens`。试出来的写法会记住
- `custom_auth_header`：默认 `Authorization: Bearer <key>`；有的网关要 `api-key: <key>`，就填 `api-key`
- 价格不填就按 terra 估算（宁可高估，用于每日上限）
- key 存在钥匙串里另一条（服务名 `Mixime Custom API Key`），和 OpenAI 官方、Claude 的分开

## 花费

菜单里显示今天、本月的请求次数和估算花费，按每次请求的 token 数和 `Engine.swift` 里 `Pricing` 的官方价格算（以 OpenAI / Claude 后台账单为准，价格变了要改那张表）。luna 每次请求约 0.003 美分；Claude Opus 连续打字时约 0.13 美分，缓存过期（5 分钟没用）后的第一句约 1 美分（写缓存按输入价的 1.25 倍算）。用量记在 `~/.mixime/history.db` 的 `usage` 表。

## 数据（都在本机）

- API key：钥匙串里输入法自己名下的一条，服务名 `Mixime OpenAI API Key` / `Mixime Claude API Key`，由设置窗口（或 `--import-key`）保存。**每条只认存它的那一版程序**：钥匙串按「分区」管读取权限，自签名证书没有团队编号，分区记的是程序的 cdhash，每次重新编译都变。所以安装新版时，先让旧版（`--export-keys`）把 key 交给新版的安装程序，新版再用自己的名义存一遍；旧版只交给满足同一签名要求（同一张证书、同一个程序标识）的父进程，别的程序这样调用拿不到。旧版要是 25 号版本（0.9.13）以后的才有这个功能；临时签名的版本之间交接不了。读取时绝不弹窗（`SecKeychainSetUserInteractionAllowed(false)` + `kSecUseAuthenticationUIFail`，这两个接口苹果标了过时，编译有警告，但对登录钥匙串仍是唯一可靠的办法）。终端里的 `OPENAI_API_KEY` 那一条留给 Python 原型，输入法不读它
- 输入历史：`~/.mixime/history.db`，和 Python 原型共用（`window` 列记当时的窗口标题）
- 窗口标题：用辅助功能接口（`WindowTitle.swift`）读焦点窗口的标题，只读标题，不截屏、不读窗口内容。权限按签名要求记：用固定证书签名时重新编译不用重弄；临时签名时每次重新编译后要在「系统设置 → 隐私与安全性 → 辅助功能」里删掉 Mixime 再重新允许（菜单里会提示）
- 词表：`~/.mixime/terms/*.txt`（安装时从 App 复制一份示例；改了直接编辑这里）
- Rime 用户数据：`~/.mixime/rime`（用户词频、`default.custom.yaml` 只启用全拼方案、日志）
- 日志：`~/.mixime/ime.log`，只记时间、耗时、token、费用和错误，不记你打的内容

## 文件

| 文件 | 作用 |
|---|---|
| `Sources/InputController.swift` | 按键处理：交给 Rime、空格当分隔符、停顿请求模型、模型结果放到第 1 个候选、回车等待 |
| `Sources/Rime.swift`、`RimeBridge.h` | Rime 引擎（librime C 接口）的封装；优先用 App 里自带的词库 |
| `Sources/CandidatePanel.swift` | 横向候选条 |
| `Sources/Engine.swift` | 调模型（OpenAI Responses / Chat Completions、Claude Messages）、读设置、价格表 |
| `Sources/Setup.swift` | 安装（复制、去隔离标记、加进输入法列表）、API key 设置窗口、钥匙串读写（不弹窗） |
| `Sources/English.swift` | 本机识别整句英文（NaturalLanguage + 系统英文词典） |
| `Sources/WindowTitle.swift` | 读当前窗口的标题（辅助功能接口，后台线程、带超时） |
| `Sources/Store.swift` | 历史和用量（SQLite）、词表、日志、补空格和摘名字 |
| `Sources/main.swift` | 启动方式：输入法服务 / 双击打开的安装窗口 / 命令行 `--install --deploy --register --import-key --rime --test --english --strip-echo --digit --show-setup --export-keys` |
| `export_prompt.py` | 从原型导出提示词、输出格式和默认设置 |
| `tools/bundle_libs.py` | 把 librime、插件、依赖库和它们的许可证带进 App |
| `tools/make_icon.swift` | 生成菜单栏图标 `Resources/menuicon.tiff` |
| `package.sh` | 打给别人用的 zip |
| `licenses/` | Homebrew 没带许可证文件的组件（Rime 插件、Lua），编译时复制进 App |

`build.sh` 里有一段绕过命令行工具的已知问题：旧版 `module.modulemap` 和新版 `bridging.modulemap` 重复定义 `SwiftBridging`，编译时把旧文件遮住，不改系统目录。
librime 的插件在进程正常退出时会崩，命令行模式都用 `_exit` 结束。
