# 开发说明

## 整体结构

```
按键 ──► InputController ──► Rime（librime + 雾凇拼音）──► 候选 2、3、4…（本地、实时）
              │
              └─ 停顿 0.5 秒 ──► Engine ──► 模型服务 ──► 候选 1（AI）
                     上下文：App 名、光标前后文字、最近输入、词表
```

- **候选来自两处**：Rime 在本地实时给候选，和普通输入法一样；停顿后把整句原始字母和上下文发给模型，结果回来后放到第 1 个，Rime 的候选顺延
- **不等模型**：结果没回来时回车、数字 1 上屏 Rime 的首选。只有句子里有空格（中英混打，Rime 的首选基本是错的）时，回车最多等 1.5 秒（`commit_wait_ms`）
- **只在上屏前纠正**：字还在编码区时替换候选，不去改 App 里已经上屏的文字
- **空格和标点不交给 Rime**：打字过程中的空格交给 Rime 时换成音节分隔符 `'`；标点和要打的数字只记在 `typed` 里，不交给 Rime（否则 Rime 会把拼音乱码先上屏）。`typed` 是「字符 + Rime 有没有看到」的列表，和 Rime 的输入一一对应
- **选过一部分词**：模型仍然拿到整句原始字母，另外告诉它「用户已经选好的开头」，输出必须以它开头，不以它开头的结果丢弃
- **整句英文**：本机识别（`English.swift`：NaturalLanguage 判英文置信度 ≥ 0.85，并且每个词都在 `/usr/share/dict/words` 里），第 1 个候选直接放原文，不等模型；模型有修正才替换
- **「abc」原样字母候选**（`CandidateOrder.swift`，0.9.19）：永远不排第 1。满足任一条排第 2：是英文单词（`English.isWordCandidate`）；这串字母最近一次是按原样上屏的（`Store.typedLiterally`，启动时从历史库算出、只在内存里）；不含空格且带 `@ _ /` 或「字母或数字 + `.` + 字母」；不含空格、至少 3 个字母、有元音、不能完整切成拼音音节（`Pinyin.isFull`，不收 m、n、ng 这类叹词音节）。其余排第 5。排第 2 时 Rime 第 2 个及以后有一模一样的就不再显示 Rime 那个；Rime 已经排第 1 就不显示「abc」。代价：拼音打错（`jintain`）、打到一半（`nihaom`）也会排第 2，Rime 原来的第 2 个退到第 3
- **句尾空格不算句子变了**（0.9.19）：`currentKey` 用 `aiSentence`（去掉首尾空格、连续空格合成一个），只多打了句尾空格时模型结果、英文判断都不作废，发给模型、「abc」候选、`Store.typedLiterally` 也都用这个。中间新加的空格算变了（`xian` / `xi an`），照常请求。Shift+回车仍然上屏你打的原样（带空格）
- **词表里的历史高频词**（`Store.frequentTerms` / `TermCounter`，0.9.21）：提示词词表 = `~/.mixime/terms/*.txt` + 历史里反复出现的英文词和标识符。以前按原样计数、最多 200 个，用久了会到上限，混进 the、can、you 这类常用词（you、can 也是拼音，可能让模型把拼音打成英文），还有 Figma / figma 这样的重复。现在去掉常用英文词（`TermCounter.commonEnglish`：虚词、代词、助动词、常用动词副词、缩写的前半截；表里不放名词，产品名、人名这类名词都留在词表里，只去掉 thing、time、way 这几个最泛的），大小写合并后计数、用最常见的写法，最多 80 个、至少 3 次（`frequent_terms_max` / `frequent_terms_min_count`）。再由模型每天筛一遍（`TermFilter.swift`，`filter_terms_with_model`，默认开）：还没判过的候选只发词给当前模型服务，留名字、标识符、术语，去普通英文词，判断按词存在 `~/.mixime/term_filter.json`；为了筛完还够 80 个，候选多取到 3 倍（至少 200 个）。试过苹果自带的词性标注（NLTagger）代替：虚词标得对，但单个的陌生名字标得乱（产品名标成感叹词、动词、形容词），按「只留名词」会删掉要留的词，没用。原型的 `History.frequent_terms` 没改。`Mixime --terms-test` 用合成句子和假模型测，`--filter-terms` 用真模型试
- **模型结果缓存**（`AICache.swift`，0.9.19）：只在内存里，最多 50 条、5 分钟过期。键是整句 + 选定位置 + 已选开头 + App、窗口标题、光标前后文字 + 模型设置。结果回来就按请求时的键存（请求在路上时加了空格也留着）；整句变了先查缓存，命中直接显示，不等停顿、不请求、不记用量，日志记 `ai cache hit`。没改「取消过时请求」：加空格后停顿超过 0.5 秒，新请求会取消旧的，旧结果就进不了缓存

## 目录

| 文件 | 作用 |
|---|---|
| `ime/Sources/InputController.swift` | 按键处理、停顿请求、回车等待、菜单 |
| `ime/Sources/CandidateOrder.swift`、`Pinyin.swift` | 候选条的排列（模型、英文、「abc」、Rime），拼音音节表 |
| `ime/Sources/AICache.swift` | 模型结果的短时缓存（内存里） |
| `ime/Sources/Rime.swift`、`RimeBridge.h` | librime C 接口的封装 |
| `ime/Sources/Engine.swift` | 设置、调模型（OpenAI Responses / Chat Completions）、价格表、每日上限 |
| `ime/Sources/Setup.swift` | 安装、设置窗口、钥匙串读写 |
| `ime/Sources/English.swift` | 整句英文识别 |
| `ime/Sources/WindowTitle.swift` | 用辅助功能接口读当前窗口的标题（后台线程、带超时） |
| `ime/Sources/Store.swift` | 输入历史和用量（SQLite）、词表、日志 |
| `ime/Sources/CandidatePanel.swift` | 横向候选条 |
| `ime/Sources/main.swift` | 启动方式：输入法服务 / 安装窗口 / 命令行 |
| `ime/build.sh` | 编译成自包含的 `build/Mixime.app` |
| `ime/tools/bundle_libs.py` | 把 librime、插件、依赖库和它们的许可证带进 App |
| `ime/package.sh` | 打成 `dist/Mixime-<版本>.zip` |
| `prototype/engine.py` | **提示词和输出格式只在这里维护**，`ime/export_prompt.py` 编译时导出 |
| `prototype/tune_eval.py`、`bench.py`、`echo_eval.py` | 评测：准确率、延迟、token；有前文时会不会把前文抄进结果 |
| `prototype/testset.tsv`、`testset_holdout.tsv` | 测试集和留出集 |

## 编译和调试

```bash
brew install librime python
cd ime
./build.sh      # 编译；第一次会把雾凇拼音下载到 ~/.mixime/rime-ice（MIXIME_RIME_ICE 可以改位置）
./install.sh    # 装到 ~/Library/Input Methods，加进输入法列表
```

`build.sh` 做的事：

1. 从 `prototype/engine.py` 导出提示词、输出格式和默认设置到 App 的 `Resources/`（只用 Python 标准库，有 `prototype/.venv` 就用它，否则找 3.10 以上的 `python3`）
2. 用命令行工具的 `swiftc` 编译，链接 Homebrew 的 librime。有些机器的命令行工具里残留旧的 `module.modulemap`，会和 `bridging.modulemap` 重复定义 `SwiftBridging`，脚本在编译时用 vfsoverlay 遮住它，不改系统目录
3. `tools/bundle_libs.py` 把 librime、4 个插件和 11 个依赖库复制进 `Contents/Frameworks`，引用改成 `@rpath`，附上许可证。App 里的库是为 macOS 15 编译的，所以要求 macOS 15+，只支持 arm64
4. 在 `build/tmp` 里用 `rime_deployer` 编译词典，和雾凇拼音源文件一起放进 `Contents/SharedSupport/rime-ice`，新机器上不用再编译
5. 签名：钥匙串里有「Mixime Local Signing」代码签名证书时用它（固定签名，见下面「踩过的坑」），没有就临时签名（ad-hoc）；然后把编译目录这份从 LaunchServices 撤掉登记

命令行测试（不用装进系统）：

```bash
build/Mixime.app/Contents/MacOS/Mixime --rime "haodemingtianjian"     # 看 Rime 的候选（用临时目录，不碰正在用的词库）
build/Mixime.app/Contents/MacOS/Mixime --english "how about you"      # 整句英文识别
build/Mixime.app/Contents/MacOS/Mixime --order json zhangsan [--learned] # 「abc」候选排第几（--learned：当作上次按原样上屏过）
build/Mixime.app/Contents/MacOS/Mixime --ai-cache-test                # 模型结果缓存：存、取、过期、键不同不命中
build/Mixime.app/Contents/MacOS/Mixime --swap-test                    # 安装时的对调（只在临时目录里，不碰系统）
OPENAI_API_KEY=... build/Mixime.app/Contents/MacOS/Mixime --test "haodemingtianjian" 微信   # 调模型：[App] [光标前] [已选开头] [光标后]
MIXIME_HOME=/tmp/fresh build/Mixime.app/Contents/MacOS/Mixime --rime "rq"  # 用空目录模拟新机器
```

日志在 `~/.mixime/ime.log`。

## 踩过的坑（改代码前先看）

- **每次改代码都要升 `ime/Info.plist` 里的 `CFBundleVersion`。** 系统（LaunchServices）会登记好几份同一个标识的 Mixime.app（编译目录、安装包目录、`~/Library/Input Methods`）。启动输入法时它可能挑中别处那份。`main.swift` 的规则是：只有「输入法」文件夹里还没装同一个版本时才显示安装窗口，否则不管从哪里启动都当输入法。版本号不变，别处的旧副本就会被当成同一个版本。排查：
  ```bash
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -dump | awk '/^path:/ {p=$0} /local.mixime.inputmethod.Mixime/ {print p}'
  ```
- **钥匙串绝不能弹窗。** 输入法读钥匙串时如果弹授权窗口，窗口会抢键盘焦点，看起来像卡死；点「允许」只放行一次，于是反复弹。所以启动第一步是 `SecKeychainSetUserInteractionAllowed(false)`，查询都带 `kSecUseAuthenticationUIFail`。key 存在输入法自己名下（服务名 `Mixime OpenAI API Key`），签名变了读不到旧的就新存一条。固定证书签名（自己做一张自签名的代码签名证书，取名「Mixime Local Signing」放进登录钥匙串，`build.sh` 会自动用它；第一次签名时钥匙串弹窗点「始终允许」，只点「允许」会每个文件弹一次）让签名要求变成「证书根 = 这张证书」，**辅助功能权限**以后重新编译都不用重弄。**但钥匙串里的 key 还是每次编译都要重存**：钥匙串条目除了认签名要求，还有一张「分区」表，自签名证书没有团队编号，分区记的是存它的那个程序的 cdhash，换一版程序（cdhash 变了）就过不了，又不许弹窗，于是读不到。`security dump-keychain -a` 能看到每条的 `partition_id` 是 `cdhash:…`。0.9.13 起的办法：安装时先让旧版（`--export-keys`）把 key 交给新版的安装程序，新版再用自己的名义存一遍（`Installer.carryKeys`）。旧版只交给满足自己签名要求的父进程（`SecCodeCopyGuestWithAttributes` 取父进程、`SecCodeCheckValidity` 对自己的签名要求），从 shell 或临时签名的冒充程序调用都拿不到（测过）。更早的版本不认这个参数（会当成输入法跑起来不退出），所以只在装好的版本 ≥ 25 时调用。开发时：装好的版本 ≥ 25 时 `install.sh` 会自动交接，不用再 `--import-key`；交接不了时（比如从临时签名换过来）再用装好的那份跑 `--import-key`（读环境变量里的 `OPENAI_API_KEY`、`ANTHROPIC_API_KEY`）。注意这张证书的私钥在这台电脑上，codesign 被点过「始终允许」，理论上这台电脑上的其他程序也能拿它签名冒充；同事的电脑上没有私钥，不受影响。**坑：从终端 `open` 启动的输入法会继承终端的环境变量**，`Engine.key()` 又先看环境变量，于是一直能用、掩盖了读不到钥匙串的问题（2026-11-29 才发现，之前以为固定签名后 key 也不用重存，README 和 0.9.5～0.9.12 的发布说明都写错了）。装完要用 `env -i HOME=$HOME /usr/bin/open ~/Library/Input\ Methods/Mixime.app` 启动，看 `ime.log` 里启动时那行 `keys readable: openai=… claude=…`。命令行直接跑的 Mixime（`--test`、`--show-setup`）也一样，只读得到同一版程序存的 key
- **安全输入时完全不介入。** `IsSecureEventInputEnabled()` 为真（密码框、终端的「安全键盘输入」）或者当前 App 在 `blocked_apps` 里时，按键原样交还给 App
- **librime 在进程正常退出时会崩**（C++ 静态析构 `rime::Service::~Service` → 释放会话的 `ConcreteEngine` → 释放 `rime::Filter` 时 SIGSEGV，有输入会话时才会，2026-11-29 工作电脑上用 osascript 退出 0.9.16 时留下了崩溃报告）。命令行模式都用 `_exit` 结束；输入法本身（0.9.18 起）在 `NSApplication.willTerminateNotification` 里写完日志就 `_exit(0)`。`Mixime --quit-test` 模拟一次正常退出（临时数据目录、建一个会话打几个字），`MIXIME_QUIT_TEST_NO_FIX=1` 时不跳过析构，可以对照着复现崩溃
- **不要多个进程同时用同一个 Rime 用户目录**，LevelDB 会损坏。命令行 `--rime` 因此用临时目录
- **辅助功能权限按签名记。** 临时签名每次编译都会变，系统设置里开关看着开着，`AXIsProcessTrusted()` 却是假。临时签名时每次装完新版本，要在「系统设置 → 隐私与安全性 → 辅助功能」里删掉 Mixime 再重新允许；用固定证书签名就不用（见上一条）。授权提示只在用户点菜单项或设置窗口按钮时弹，打字过程中绝不弹；也不要从命令行请求，命令行进程的权限算在终端头上。读标题会阻塞（App 卡住时最多等 0.2 秒），所以每句开头在后台线程读一次
- **Mixime 声明一个「简体中文」输入模式 `local.mixime.inputmethod.Mixime.Hans`（0.9.16 测试版起，第一个正式版是 0.9.18），和搜狗、豆包、鼠须管一样。** 系统里是两个输入源：输入法本身（`TISTypeKeyboardInputMethodModeEnabled`，不能直接选）和模式（`TISTypeKeyboardInputMode`，菜单里选的是它）。菜单和添加列表里显示的名字在 `Resources/*.lproj/InfoPlist.strings`。0.9.5～0.9.15 没有声明模式（`TISTypeKeyboardInputMethodWithoutModes`）。2026-11-29 一台新装的 macOS 15.6.1（公司管理）上装 0.9.16 测试版：系统认出的结构和搜狗一样；「+」里起初没有 Mixime 的真正原因是系统设置键盘页的名单缓存过期（见下面沙盒缓存那条），删掉缓存后就有了。声明模式和这个问题无关，但和主流输入法一致，留着。0.9.6 加过、0.9.8 撤回过同样的声明
- **连接名用系统默认的 `<程序标识>.Connection`（0.9.9 起）。** InputMethodKit 只认内置白名单（只有苹果自家的 22 个输入法）里的自定义 `InputMethodConnectionName`，其他的会被拒绝、改用默认名（`+[IMKServer connectionNameFor:]`）。搜狗等第三方输入法的自定义名字同样被拒绝，但系统会改走老的连接方式，照样能用，所以这不是故障原因；0.9.9 起 Info.plist 不写这个键，`IMKServer` 用 `<程序标识>.Connection`，日志里不再出现这条拒绝
- **改 Info.plist 里的结构性声明（输入模式、连接名等）要非常谨慎。** 改完重装后系统常会把输入法从菜单里弄丢或选不上，往往要注销重新登录才恢复；只改版本号的重装没这个问题
- **不要在 Claude Code 等沙盒环境里调用 `TISEnableInputSource` / `TISDisableInputSource` / `TISSelectInputSource`。** 沙盒写不了输入法设置，停用生效、启用写不进去，系统状态会变得不一致
- **沙盒 App 各自缓存一份输入法名单，装新输入法不会让它过期。** 微信、备忘录、系统设置的键盘页（`com.apple.Keyboard-Settings.extension`）这类沙盒进程在 `$(getconf DARWIN_USER_CACHE_DIR)<程序标识>/com.apple.IntlDataCache.le` 和 `.le.kbdx` 里存着自己的一份「系统有哪些输入法」（`.kbdx` 里输入源编号是明文，能搜到 `com.sogou.inputmethod.sogou.pinyin` 这样的模式编号）。名单里没有 Mixime 的：系统设置「+」里找不到它（2026-11-29 新电脑，⌘Q 重开系统设置也不行，删掉这两个文件再打开就有了）；按 🌐 切过去时系统的切换框（TextInputUI `_selectCurrentInputSource`）拿到空值又 `CFRelease`，App 闪退（2026-11-28 微信）；截图后恢复不了输入法、跳回别的（iShot）。
  - 为什么不过期（2026-11-29 在这台电脑上对 `.le` 文件得出的，部分是推断）：`.le` 里每个输入法 / 键盘布局文件夹（系统、`/Library`、`~/Library` 各一条）记着一个时间，是**系统上次完整扫描时**文件夹里内容的修改时间。完整扫描只在登录时做，`TISRegisterInputSource` 只把新输入法加进系统那份名单、不更新这些时间：这台电脑当天重装了十几次，系统那份（缓存目录根下的 `com.apple.IntlDataCache.le`）记的 `~/Library/Input Methods` 时间一直是前一天 20:44（那次登录前最后一次安装），文件夹实际修改时间是当天 15:40；11-28 20:19 生成的一份缓存里已经有 Mixime，记的却还是 2016 年的时间。App 的缓存和系统那份时间对得上就继续用，所以装完新输入法，之前生成的 App 缓存一直是旧的，直到注销登录（11-28 21:36 那次注销后，当时开着的 App 的缓存全部重建、都有了 Mixime）。备忘录在新电脑上重开时自己重建了，可能是它的缓存比那台电脑上次登录还早
  - 处理（0.9.17 测试版起，正式版 0.9.18）：装好的那份每个版本第一次启动时（`Installer.clearStaleCachesOncePerVersion`），以及设置窗口点「打开键盘设置」时（先让系统设置退出），删掉名单里没有 `local.mixime.inputmethod.Mixime.Hans` 的那些 App 缓存，App 下次用到时自己重建。只删这两个文件；日志里记 `caches: cleared N stale input source caches: <程序标识>…`。`Mixime --stale-caches` 只列不删。已经开着的 App 内存里还是旧名单，要重开一次（没验证删文件能不能让开着的 App 自己刷新）
  - 别的输入法为什么没这个问题：没查清。搜狗、豆包在那台新电脑上是缓存生成之前就装好的；用户说装别的输入法从来不用注销
- **不要在命令行里调用 `TISEnableInputSource`**：新系统会弹「Allow Mixime to enable Mixime?」，发起的进程退出后弹窗点不动；在 Claude Code 这类受限的命令行里调用还会把输入法状态弄乱。命令行 `--install` 只复制和注册、不启用（0.9.15 起）。注册后系统不一定马上列得出新输入法，最多等 10 秒（5 秒时再注册一次）。每一步都写进 `ime.log`（`install:` 开头：注册结果、每个输入源的类型、`enableCapable`、`selectCapable`、是否已启用、启用结果、加没加进列表），装不上先看这几行。只读的排查脚本是 `tools/diagnose_input_source.sh`（要在终端 App 里跑，受限命令行里看到的输入法状态可能不一样）
- **安装流程（0.9.17 测试版起，正式版 0.9.18）：下载的那份只负责复制、注册，装完马上把活交给装好的那份，自己退出。** 2026-11-29 新电脑上，装完后安装窗口一直开着（从 AppTranslocation 运行，程序标识和输入法相同），用户切到 Mixime 时系统没有去启动 `~/Library/Input Methods` 里那份，打不了字；结束安装窗口的进程后，系统（`imklaunchagent`）马上启动了装好的那份。所以现在：点「安装」→ 复制、注册、准备词库 →（`Installer.openInstalled`）带 `--welcome` 启动装好的那份（已经在运行就发分布式通知 `local.mixime.inputmethod.Mixime.showWelcome`）→ 下载的那份退出。装好的那份一边当输入法，一边显示设置窗口：第 1 步还没加进列表就调一次 `TISEnableInputSource`（弹窗挂在它身上，它不退出，点得动），每秒查一次状态（`Installer.added()`：能选的那个输入源已启用，有模式时输入法本身也已启用），6 秒后还没加进去就教用户在系统设置里手动加。不在「输入法」文件夹里的那份再也不当输入法：已经装了同一个版本时，再双击下载的那份也是交给装好的那份显示设置窗口、自己退出（以前会默默当输入法开着，同样挡住装好的那份）
- **注册前要把 App 的修改时间改成现在（0.9.17 测试版起 `Installer.install` 复制完就改）。** `TISRegisterInputSource` 返回 0 也不一定生效：系统发现 App 的修改时间不比它记得的新，就不重新读。复制（`copyItem`）会保留原来的修改时间。2026-11-29 在这台电脑上：一次安装复制到一半卡住（见下一条），旧版已删、新版只有半个，系统趁这段时间把 Mixime 从名单里拿掉了；之后完整复制、注册两次都返回 0，名单里还是没有 Mixime，注销以外的办法看起来都没用。`touch` 一下 App 再注册，系统名单里马上有了 Mixime 和 Hans 模式
- **从「文稿」「下载」等受保护的文件夹直接运行安装程序（没有被系统挪到 AppTranslocation 的那种），复制时会弹「访问文稿文件夹」的授权窗**，没人点之前复制一直卡在系统调用里（安装是在主线程上做的，窗口也会卡住）。开发时 `ime/build` 在 ~/Documents 下就会这样；测安装流程时先把 App 复制到临时目录再 `open -n … --args --click-install`（和点「安装」走同一段代码）。从网上下载、带隔离标记的 App 系统会挪到 AppTranslocation 里运行，不经过这些文件夹
- **启用要由装好的那份来调。** 那台公司管理的新电脑（macOS 15.6.1）上，0.9.16 从安装程序（AppTranslocation 里的下载副本）调 `TISEnableInputSource`：返回 0、没启用、也不弹窗。0.9.17 改成装好的那份在设置窗口里调：同样返回 0、当时还没启用，但系统弹了征求同意的窗口，用户点了以后约 5 秒加进了列表，不用手动添加。这台 15.1 上旧版已经启用过，装新版时直接就是启用状态。设置窗口在调用后 30 秒内显示「系统弹窗问是否允许时，请点允许」，之后才改成教用户手动添加
- **装之前就开着的 App 不一定要重开。** 新电脑上「文本编辑」从 11-12 起一直开着，它的名单缓存在 0.9.17 删掉的那批里，删后马上重建、里面有了 Mixime，不重开就能切过去打字。README 里「切不到或闪退就重开那个 App」留着当后备（微信没测过）
- **结束正在运行的 Mixime 后，当时连着它的 App 可能不再连它**：新电脑上排查时 kill 过 Mixime，当时正连着它的 Claude 之后一直用不了 Mixime，重开 Claude 才好；当时没连着的 App 不受影响。升级时安装程序会强制结束旧版，当时连着旧版的 App 可能也会这样（推断，没验证）。README 里写了「重开那个 App」
- **排查输入法启动**：`defaults write com.apple.imklaunchagent IMKLaunchAgentGeneralDebugging -bool YES`，再重启 `imklaunchagent`，系统日志里能看到它启动输入法的请求参数；用完 `defaults delete com.apple.imklaunchagent IMKLaunchAgentGeneralDebugging`。注意 `imklaunchagent` 日志里的 `LaunchInputMethod() Error, status=-50` 是 `com.apple.PressAndHold` 的，不是 Mixime 的（这两条都是新电脑那边查出来的）
- **升级时不能让 `~/Library/Input Methods/Mixime.app` 消失，哪怕几秒。** 0.9.19 及以前的安装程序先删旧版再复制新版（约 50 MB）。2026-11-30 一台公司管理的 macOS 15.6.1 从 0.9.17 升级 0.9.19 后，菜单栏的输入法菜单里没有了 Mixime：装完 1 分多钟时系统输入法清单里整个没有它，全局缓存 `com.apple.IntlDataCache.le.kbdx` 重建后又有了、`enabled=1`，`com.apple.inputsources` 里也是启用的，重启 TextInputMenuAgent 也没用，在系统设置里删了再加才好。推断：空档里系统把它从菜单用的启用名单里拿掉了，之后没有新的「启用」事件，菜单不刷新。这台电脑以前只升版本号的重装没出过（可能复制得快、空档短）。0.9.20 起（`Installer.install`）：先复制到 `~/Library/Caches/local.mixime.inputmethod.Mixime/install/`，在那里改修改时间、去隔离标记，再结束旧版，用 `renamex_np(…, RENAME_SWAP)` 一次对调，最后删掉换下来的旧版；对调失败才退回先删再移（日志 `install: swap failed`）。这台电脑上装 36 时每 2 毫秒查一次，路径一次都没消失。是否真能避免菜单丢失，要在出过问题的那台电脑上再升级一次才知道

## 调提示词和评测

提示词在 `prototype/engine.py` 的 `SYSTEM_TEMPLATE`。改完重新编译输入法就会带上。

```bash
cd prototype
python3 -m venv .venv && source .venv/bin/activate && pip install openai
export OPENAI_API_KEY=...
python3 tune_eval.py --model gpt-6-luna --no-fixes --effort low --reps 3 --tag 我的改动
```

- `testset.tsv` 用来看错题；`testset_holdout.tsv` 是留出集，**只看总分、不看错题**，防止改动只对那几句有效
- 提示词里的示范句**不要用测试集里的句子**，否则分数会虚高
- 「内容正确」忽略空格、标点和大小写，衡量转换和纠错本身；「完全一致」连格式也算
- 先估算花费再跑。luna 跑一遍两个测试集（100 句 × 3 遍）约 $0.02

### 目前的结论

| 模型 | 测试集内容正确 | 留出集内容正确 | 延迟 p50 | 每次请求 |
|---|---|---|---|---|
| gpt-6-luna，effort low（默认） | 97% | 95% | 约 0.75 秒 | 约 $0.00005 |
| gpt-6.1-terra，effort none | 约 100% | 约 100% | 约 1.2 秒 | 约 $0.0003 |
| Claude Sonnet 5.5，effort low + Rime 首选 | 96% | 100% | 约 1.1 秒 | 约 $0.0006 |
| Claude Opus 5.5，effort low + Rime 首选 | 99% | 100% | 1.0～1.8 秒，p90 约 1.9 秒 | 约 $0.0013 |

- 输入法里能选 Claude Opus 5.5（0.9.13 起，用单独的 Claude key）。Sonnet、Haiku 只能在 config.json 里手动写模型名
- Opus 5.5 关不掉思考，但 effort low 时基本不思考（输出约 20 个 token）。准确率和「terra + Rime 首选」持平，比 Sonnet 好；在几句真实打错过的难句上，Opus 全对，Sonnet 只对约 2/3。代价是更慢更贵

- luna 的错误多是「很确定地错」：连写拼音切分（`wohenyiqiqu`）、少见词（`youmeiyuan` 被认成「有没有元」，其实是「有美元」）。长句错得多，所以「自动」档在 24 个字母以上换 terra
- 试过但没采用：
  - 把 Rime 的拼音切分给模型参考：Rime 切错时反而误导模型，整体负收益
  - 让模型不确定时给第二个答案：输出 token 变成 3 倍，第一答案反而变差
- 英文语法纠错只针对英文。没限定时，模型会给中文加字（我 → 我们）
- 提示词超过 1024 tokens 后，OpenAI 的提示词缓存开始命中，延迟降 100～150 毫秒，输入费用降到 1/10

#### 提高准确率、省 token 的实验（对所有模型都适用的经验）

都用 `tune_eval.py` 跑，测试集上 2～3 遍取平均，最后用留出集验证一次。

| 做法 | 结果 | 结论 |
|---|---|---|
| **把 Rime 按词库拼出的整句首选当参考**（`--rimecand`） | 强模型：难句大幅变好（terra 58% → 100%，Sonnet 5.5 33% → 67%），测试集、留出集不退步；弱模型（luna）被带偏，测试集掉 8～13 个点 | 只给强模型用。每次只多约 45 个输入 token |
| **精简提示词**（`--compact`，规则不变、措辞压短、示例 10 → 5 条） | 读取的 token 少约 29%，terra、Sonnet、luna 准确率都不变，terra 每次便宜约 12%、快约 0.1 秒 | 采用。给 GPT 用时要保持在 1024 token 以上，不然不走缓存 |
| 让模型先写拼音再写字（`--segfirst`） | 不提高准确率，每次多 15～25 个输出 token，慢 0.1～0.3 秒 | 不用 |
| 把 Rime 的拼音切分给模型（`--seg`） | luna、Sonnet 都没提高 | 不用 |
| Claude 开思考（adaptive）+ low / medium | 模型自己决定不思考，输出还是约 20 个 token，效果不变 | 没用 |
| Claude 开思考 + high | 只在难句上思考：难句准确率最高（Sonnet + Rime 首选 92%），但难句要 2～4 秒、输出约 200 个 token | 太慢，不适合当默认 |
| 用子代理（Claude Code 里的子 agent）代替 API 测 | 会高估：子代理会思考、能看到整批句子 | 只能粗看，选模型要用 API 测 |
| 不让模型把输入框里的前文抄进结果（`echo_eval.py`） | luna low 在前文没说完（以「，」结尾或没标点）时常把整句重写一遍：9/36。改系统提示词第 8 条 + 加示例能到 0/36，但 luna 的纠错跟着变差（同一句打错的拼音 6/6 → 0/6）；只在用户消息里写明「已经在输入框里，你的结果接在它后面，不要重复」：4/36，没有前文时请求不变 | 用后者，剩下的由输入法确定性地去掉（`Text.stripEchoedContext`：结果开头和前文结尾重合、重合部分有汉字、原始字母又对不上它的拼音时去掉）。luna 对系统提示词很敏感，改一条规则别的句子也会变，改之前后都要跑 tune_eval |

## 发布

1. 升 `ime/Info.plist` 的 `CFBundleShortVersionString` 和 `CFBundleVersion`
2. `cd ime && ./package.sh`，产物是 `dist/Mixime-<版本>.zip`。`安装说明.txt` 里的源代码地址取自 `MIXIME_REPO_URL`，没设就用 git 的 origin
3. 在 GitHub 上建 Release，上传这个 zip

没有苹果开发者账号，所以只能临时签名、不能公证，用户第一次打开要去「隐私与安全性」点「仍要打开」。
