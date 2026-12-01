# 中英混输 + 自动纠错：原型

这个原型只验证输入法里最关键的一步：把你敲出来的原始字母串（拼音、英文、代码标识符混在一起，可能有错字），连同上下文交给大模型，得到最终要上屏的文字。

输入法本体在 [../ime](../ime)，提示词就是从这里导出的。

```
你敲：  wo jintain yao qu kai meetng
得到：  我今天要去开 meeting
纠错：  jintain → 今天，meetng → meeting
```

## 文件

| 文件 | 作用 |
|---|---|
| `engine.py` | 核心：提示词、调用模型、解析结果。GPT 和 Claude 两个后端按模型名自动切换 |
| `history.py` | 本地输入历史（SQLite，只存在本机） |
| `terms.py` | 用户词表：加载 `terms/*.txt`，扫描代码仓库生成标识符词表 |
| `mixime.py` | 交互试打 |
| `bench.py` | 用测试集评估准确率和延迟，对比不同模型 |
| `tune_eval.py` | 调提示词用：同一组测试跑几遍取平均，另用留出集检查有没有过拟合 |
| `testset_holdout.tsv` | 留出测试集，调提示词时只看总分、不看错题 |
| `testset.tsv` | 测试集，**请加入你自己平时真实会打的句子** |

## 准备

1. **Python 3.10 以上**。macOS 自带的 3.9 不行，用 `brew install python` 装一个新的。
2. 安装依赖：
   ```bash
   cd prototype
   python3 -m venv .venv && source .venv/bin/activate
   pip install openai anthropic      # 只用一边的话装一个就行
   ```
3. **API key**。默认用 GPT（`gpt-6-luna`），也可以用 Claude，两边可以同时配置：
   - **GPT**：ChatGPT Pro 每月附带和订阅价格相同的 API 额度（Plus 没有）。在 ChatGPT「设置 → Billing」里领取额度，并选择接收额度的 API 组织，然后在 OpenAI Platform 里创建 API key。
   - **Claude**：Max、Ultra 等订阅每月附带 API 额度。在 claude.ai「设置 → Billing」的「API credits」里建一个（或绑定已有的）Claude Console 组织。
     只在自己电脑上用时**不需要 key**：装 Anthropic 的命令行工具 `ant`，运行 `ant auth login` 在浏览器里登录，Claude 的 SDK 会自动用这个登录状态。
     也可以在 Console 里创建 API key，设成 `ANTHROPIC_API_KEY`。注意：用 `ant` 登录时不要设置这个变量，设成空值也会盖过登录状态
   ```bash
   export OPENAI_API_KEY=sk-...
   python3 mixime.py --list-models      # 看看账号里能用哪些模型
   ```

## 试打

```bash
python3 mixime.py --app 微信 --window 小王
```

每一行相当于"打完一句、按回车上屏"。结果会存进本地历史，后面的句子会自动带上同一个 App 里最近说过的话。可用的命令：

- `:app VS Code`：切换场景
- `:win orders-service — handler.go`：设置窗口标题
- `:before 文字`：模拟输入框里光标前已有的内容
- `:hist`：查看会带上的历史
- `:forget`：清空历史

## 生成项目词表

```bash
python3 terms.py scan ~/code/你的项目 ~/code/另一个项目 -o terms/code.txt
```

脚本会提取驼峰、下划线风格的标识符和配置文件里的服务名（例如 `getUserById`、`orders-service`），按出现范围排序。你打 `getuserbyid`，模型就能还原成 `getUserById`。

`terms/` 下的所有 `.txt` 都会被加载，也可以手写一个文件放常用词和人名。

## 评估

```bash
python3 bench.py                                    # 默认模型（gpt-6-luna）
python3 bench.py --models gpt-6-luna,gpt-6.1-terra,gpt-6.2-sol
python3 bench.py --models gpt-6-luna,claude-haiku-5-5,claude-sonnet-5-5   # GPT 和 Claude 混着比
python3 bench.py --ablate                           # 有上下文 / 没上下文各跑一遍
```

结果表里每一列的意思：

- **完全一致**：和期望结果一字不差。
- **内容正确**：忽略空格、标点和大小写后一致，衡量转换和纠错本身对不对。
- **p50 / p90 / ≤1秒**：延迟。你能接受打完后约 1 秒出整理结果，而输入法会在你停顿时提前发请求，所以按回车时实际要等的时间比这里更短。

## 默认配置

- 每个模型都按"尽量快"调过：
  - GPT 的推理深度默认 `none`（老的 gpt-5 系列用 `minimal`）
  - Claude 的 effort 默认 `low`；Haiku 和 Sonnet 关闭了思考，Opus 5.5 的思考关不掉
  - 想用准确率换速度时，加 `--effort low` 或 `--effort medium`
- GPT 请求设了 `store: false`，OpenAI 不保存这次对话。
- Claude 的 Opus 和 Sonnet 开了服务端 fallback：偶尔被安全分类器误拒时，服务端会自动换模型重试。
- 规则和词表放在请求最前面，便于命中提示词缓存，同一个对话里连续打字更便宜，也更快。
- 汉字和英文、数字之间的空格由代码统一补（`tidy_spacing`），不靠模型记规则。
- 历史和光标前文字里出现过的标识符（orders-service、deploy.sh、getUserById）会被单独摘出来交给模型，你打 `order svc`、`delpoy.sh` 时按它们的写法还原。
- 结构化输出第一次请求要编译，会慢一点。`bench.py` 会先预热一次，不计入统计。
- `--punct auto|comma|space|none`：标点模式。`auto`（默认）由模型整理标点：分句加逗号、并列词加顿号、问句加问号；句末句号看场景，聊天里不加，邮件、文档里加。其余三种只用你自己打的标点，分句之间的空格分别变成逗号、保留、去掉。

## 隐私

- 历史存在 `~/.mixime/history.db`，文件权限是只有你自己能读。
- `:forget` 清空历史，`--no-history` 完全不读不写。
- 发给模型的内容只有：规则、词表、当前 App 和窗口标题、最近的输入历史、这次敲的字母。

## 输入法

原型验证过的逻辑已经做成了输入法，在 [../ime](../ime)。提示词和输出格式仍然只在这里的 `engine.py` 里维护，
输入法编译时用 `ime/export_prompt.py` 导出，所以调完提示词重新编译输入法就行。
