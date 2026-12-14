import Carbon
import Cocoa
import InputMethodKit

// 启动方式：
//   系统当作输入法启动（App 在 ~/Library/Input Methods 里）→ 输入法服务；带 --welcome 时再显示设置窗口（安装程序交过来的）
//   双击打开（App 在别的地方，比如下载文件夹）→ 安装窗口；那里已经装了同一个版本 → 交给装好的那份显示设置窗口，自己退出
//   命令行：--install 安装（开发时 install.sh 用）、--deploy 准备词库、--register 注册、--rime / --test 测试

/// 附属程序默认没有菜单，⌘V、⌘C 这些快捷键要靠「编辑」菜单才能用（菜单栏上看不到它）
func installEditMenu() {
    let main = NSMenu()
    let editItem = NSMenuItem()
    let edit = NSMenu(title: "编辑")
    edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    edit.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    editItem.submenu = edit
    main.addItem(editItem)
    NSApplication.shared.mainMenu = main
}

KeyStore.disableKeychainUI()  // 任何启动方式都绝不弹钥匙串窗口

/// librime 在进程正常退出时，C++ 静态析构（rime::Service::~Service → ConcreteEngine::~ConcreteEngine →
/// 释放 rime::Filter）会崩，留下崩溃报告（2026-11-29 工作电脑上用 osascript 退出 0.9.16 时出过）。
/// 输入法被要求退出时（osascript quit、注销、关机）写完日志就直接结束进程，跳过析构
func exitWithoutDestructorsOnQuit() {
    NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
        Log.write("quit")
        Log.flush()
        _exit(0)
    }
}

// 开发用：模拟输入法被正常退出（启动 Rime 后 1 秒调 NSApp.terminate），看会不会崩。用临时数据目录，不碰正在用的词库
if CommandLine.arguments.contains("--quit-test") {
    setenv("MIXIME_HOME", NSTemporaryDirectory() + "mixime-quit-test", 1)
    Rime.shared.start()
    let session = Rime.shared.createSession()  // 崩溃发生在释放输入会话的引擎时，所以先建一个会话、打几个字
    for scalar in "nihao".unicodeScalars { Rime.shared.processKey(session, Int32(scalar.value)) }
    // MIXIME_QUIT_TEST_NO_FIX=1：不跳过析构，看原来会不会崩（对照用）
    if getenv("MIXIME_QUIT_TEST_NO_FIX") == nil { exitWithoutDestructorsOnQuit() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { NSApplication.shared.terminate(nil) }
    NSApplication.shared.run()
}

// 升级时由新版安装程序调用：把旧版自己存的 key 交给它（只交给同一张证书签名的 Mixime，见 KeyStore.exportForParent）
if CommandLine.arguments.contains("--export-keys") {
    exit(KeyStore.exportForParent() ? 0 : 1)
}

// 开发用：把环境变量里的 key 存进输入法自己名下（不弹窗）。OPENAI_API_KEY、ANTHROPIC_API_KEY 有哪个存哪个
//   OPENAI_API_KEY="$(security find-generic-password -a "$USER" -s OPENAI_API_KEY -w)" Mixime --import-key
if CommandLine.arguments.contains("--import-key") {
    var found = false, ok = true
    for (name, kind) in [("OPENAI_API_KEY", KeyStore.Kind.openai), ("ANTHROPIC_API_KEY", .claude)] {
        guard let key = ProcessInfo.processInfo.environment[name], !key.isEmpty else { continue }
        found = true
        let status = KeyStore.save(key, kind)
        let good = status == errSecSuccess && KeyStore.read(kind) == key
        ok = ok && good
        print("\(name)：" + (good ? "已存进输入法自己名下，读取不需要授权" : "保存失败（\(status)）"))
    }
    if !found { print("没有 OPENAI_API_KEY / ANTHROPIC_API_KEY 环境变量") }
    exit(found && ok ? 0 : 1)
}

if CommandLine.arguments.contains("--register") {
    let status = TISRegisterInputSource(Bundle.main.bundleURL as CFURL)
    print(status == noErr ? "已向系统注册输入法" : "注册失败：\(status)")
    exit(status == noErr ? 0 : 1)
}

if CommandLine.arguments.contains("--install") {
    do {
        // 命令行安装只复制、注册，不去「启用」（不调用 TISEnableInputSource）：在 Claude Code 这类受限的命令行里调用，
        // 停用能生效、启用写不进去，系统的输入法状态会乱掉，要注销重新登录才恢复（这台电脑 2026-11-28、
        // 一台新电脑 2026-11-29 都出过）；新系统还会弹窗征求同意，发起的进程一退出就点不动。启用交给安装窗口或系统设置
        let kept = try Installer.install()
        if kept > 0 { print("从旧版接过了 \(kept) 个 API key") }
        print("已安装到 \(Installer.destination.path)。正在准备词库…")
        Installer.prepareDictionary()
        if !Installer.added() {
            print("还没加进输入法列表（命令行安装不做这一步）。双击 Mixime.app 用安装窗口装；"
                  + "或者在「系统设置 → 键盘 → 输入法」里点「+」，在「简体中文」下添加「Mixime 混输」。")
        }
        print(Engine.shared.keyAvailable ? "完成。" : "完成。还没有 API key：切到 Mixime 后在菜单里点「设置…」。")
        exit(0)
    } catch {
        print("安装失败：\(error.localizedDescription)")
        exit(1)
    }
}

// 测英文识别：Mixime --english "how about we meet tomorrow" "wo zai jia" ...
if let i = CommandLine.arguments.firstIndex(of: "--english") {
    for text in CommandLine.arguments[(i + 1)...] { print("\(English.isSentence(text) ? "EN " : "-- ") \(text)") }
    exit(0)
}

// 不联网测「去掉模型抄进来的前文」：Mixime --strip-echo 模型结果 原始字母 [光标前文字] [上一条输入记录] [光标后文字]
if let i = CommandLine.arguments.firstIndex(of: "--strip-echo"), i + 2 < CommandLine.arguments.count {
    let a = CommandLine.arguments
    let arg = { (k: Int) in i + k < a.count ? a[i + k] : "" }
    print(Text.stripEchoedContext(arg(1), raw: arg(2), before: arg(3), lastHistory: arg(4), after: arg(5)))
    exit(0)
}

// 不装进系统测数字键是打数字还是选候选：Mixime --digit "haode," 2 [en]（第一个参数是数字前面已经打的字）
if let i = CommandLine.arguments.firstIndex(of: "--digit"), i + 2 < CommandLine.arguments.count {
    let before = Array(CommandLine.arguments[i + 1])
    let digit = CommandLine.arguments[i + 2].first ?? "1"
    let typesNumber = MiximeInputController.digitTypesNumber(digit, previous: before.last,
        beforePrevious: before.count > 1 ? before[before.count - 2] : nil,
        english: CommandLine.arguments.count > i + 3 && CommandLine.arguments[i + 3] == "en")
    print(typesNumber ? "打数字" : "选候选")
    exit(0)
}

// 排查用：列出名单里没有 Mixime 的那些 App 缓存（装好的那份第一次启动时会删掉它们），只列不删
if CommandLine.arguments.contains("--stale-caches") {
    let stale = Installer.clearStaleInputSourceCaches(dryRun: true)
    print("名单里没有 \(Installer.modeID) 的缓存：\(stale.count) 个")
    stale.forEach { print("  " + $0) }
    exit(0)
}

if CommandLine.arguments.contains("--deploy") {
    Rime.shared.start()
    fflush(stdout)
    _exit(0)  // Rime 的插件在进程正常收尾时会崩，直接结束
}

// 不装进系统也能测联网和解析：OPENAI_API_KEY=... Mixime --test "haodemingtianjian" [App 名] [光标前文字] [已选好的开头] [光标后文字] [窗口标题] [Rime 首选]
// 换模型测：MIXIME_MODEL=claude-opus-5-5（Claude 用 ANTHROPIC_API_KEY），MIXIME_EFFORT 不填时是 low
if let i = CommandLine.arguments.firstIndex(of: "--test"), i + 1 < CommandLine.arguments.count {
    let env = ProcessInfo.processInfo.environment
    let endpoint = env["MIXIME_MODEL"].map { Settings.official(model: $0, effort: env["MIXIME_EFFORT"] ?? "low") }
    let raw = CommandLine.arguments[i + 1]
    let app = i + 2 < CommandLine.arguments.count ? CommandLine.arguments[i + 2] : ""
    let before = i + 3 < CommandLine.arguments.count ? CommandLine.arguments[i + 3] : ""
    let confirmed = i + 4 < CommandLine.arguments.count ? CommandLine.arguments[i + 4] : ""
    let after = i + 5 < CommandLine.arguments.count ? CommandLine.arguments[i + 5] : ""
    let window = i + 6 < CommandLine.arguments.count ? CommandLine.arguments[i + 6] : ""
    let rimeTop = i + 7 < CommandLine.arguments.count ? CommandLine.arguments[i + 7] : ""
    Engine.shared.refresh(force: true)
    let done = DispatchSemaphore(value: 0)
    Task {
        do {
            let r = try await Engine.shared.convert(raw: raw, ctx: InputContext(app: app, history: "", beforeCursor: before, confirmed: confirmed, afterCursor: after, window: window, rimeTop: rimeTop), endpoint: endpoint)
            let fixes = r.fixes.map { "\($0.from)→\($0.to)" }.joined(separator: "，")
            print("\(r.text)\(r.alt.isEmpty ? "" : "   [另一种：\(r.alt)]")\(fixes.isEmpty ? "" : "   [纠错：\(fixes)]")   (\(Int(r.latencyMs)) ms, \(r.model))")
        } catch {
            print("✗ \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
        }
        done.signal()
    }
    done.wait()
    exit(0)
}

// 不碰系统测安装时的「对调」（Installer.replace）：只在临时目录里用两个假的 App 目录。Mixime --swap-test
if CommandLine.arguments.contains("--swap-test") {
    let fm = FileManager.default
    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mixime-swap-test")
    setenv("MIXIME_HOME", root.appendingPathComponent("home").path, 1)  // 日志也写到临时目录
    try? fm.removeItem(at: root)
    let dest = root.appendingPathComponent("Input Methods/Fake.app")
    let staged = root.appendingPathComponent("Caches/install/Fake.app")
    func make(_ app: URL, _ text: String) {
        try? fm.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try? text.write(to: app.appendingPathComponent("Contents/version"), atomically: true, encoding: .utf8)
    }
    func version(_ app: URL) -> String? { try? String(contentsOf: app.appendingPathComponent("Contents/version"), encoding: .utf8) }
    var failed = 0
    func check(_ name: String, _ ok: Bool) { print((ok ? "✓ " : "✗ ") + name); if !ok { failed += 1 } }
    make(dest, "old")
    make(staged, "new")
    do { try Installer.replace(dest, with: staged) } catch { check("对调没有报错（\(error)）", false) }
    check("装好的位置换成了新版", version(dest) == "new")
    check("换下来的旧版删掉了", !fm.fileExists(atPath: staged.path))
    try? fm.removeItem(at: dest)
    make(staged, "first")
    do { try Installer.replace(dest, with: staged) } catch { check("第一次安装没有报错（\(error)）", false) }
    check("第一次安装：直接移过去", version(dest) == "first" && !fm.fileExists(atPath: staged.path))
    Log.flush()
    let log = (try? String(contentsOf: root.appendingPathComponent("home/ime.log"), encoding: .utf8)) ?? ""
    check("日志里是「对调」，不是退回先删再移", log.contains("swapped in the new copy") && !log.contains("swap failed"))
    try? fm.removeItem(at: root)
    print(failed == 0 ? "全部通过" : "\(failed) 项没通过")
    exit(failed == 0 ? 0 : 1)
}

// 不联网测模型结果缓存（存、取、过期、键不同不命中、条数上限）和「按原样上屏」的判断：Mixime --ai-cache-test
if CommandLine.arguments.contains("--ai-cache-test") {
    var failed = 0
    func check(_ name: String, _ ok: Bool) {
        print((ok ? "✓ " : "✗ ") + name)
        if !ok { failed += 1 }
    }
    let conv = { (t: String) in Conversion(text: t, alt: "", fixes: [], model: "test", latencyMs: 0) }
    let t0 = Date()
    let parts = ["nihao\u{1}0", "", "备忘录", "笔记", "前文", "后文", "m|low"]
    let key = { (p: [String]) in AICache.key(sentence: p[0], confirmed: p[1], app: p[2], window: p[3], before: p[4], after: p[5], model: p[6]) }
    let cache = AICache()
    cache.put(key(parts), conv("你好"), now: t0)
    check("存进去能取到", cache.get(key(parts), now: t0.addingTimeInterval(1))?.text == "你好")
    check("4 分 59 秒还在", cache.get(key(parts), now: t0.addingTimeInterval(299))?.text == "你好")
    let names = ["整句", "已选开头", "App", "窗口标题", "光标前文字", "光标后文字", "模型设置"]
    for (n, name) in names.enumerated() {
        var other = parts
        other[n] += "x"
        check("换了\(name)不命中", cache.get(key(other), now: t0.addingTimeInterval(1)) == nil)
    }
    check("5 分钟后过期", cache.get(key(parts), now: t0.addingTimeInterval(300)) == nil)
    check("过期的已经删掉", cache.count == 0)
    let big = AICache()
    for n in 0..<60 { big.put("k\(n)", conv("\(n)"), now: t0.addingTimeInterval(Double(n))) }
    check("最多 \(AICache.capacity) 条", big.count == AICache.capacity)
    check("满了先扔最旧的", big.get("k9", now: t0.addingTimeInterval(60)) == nil
          && big.get("k10", now: t0.addingTimeInterval(60))?.text == "10")
    big.put("k10", conv("新"), now: t0.addingTimeInterval(61))
    check("同一个键再存是覆盖", big.get("k10", now: t0.addingTimeInterval(61))?.text == "新" && big.count == AICache.capacity)
    check("原样上屏：一样", Store.isLiteral(raw: "json", text: "json"))
    check("原样上屏：大小写不同", Store.isLiteral(raw: "github", text: "GitHub"))
    check("原样上屏：接了句末标点", Store.isLiteral(raw: "terra", text: "terra,"))
    check("不是原样：中文", !Store.isLiteral(raw: "nihao", text: "你好"))
    check("不是原样：多了字母", !Store.isLiteral(raw: "ok", text: "okay"))
    check("原样上屏：句尾多打了空格", Store.isLiteral(raw: "json ", text: "json"))
    let norm = MiximeInputController.normalizedSentence
    check("句尾空格不算句子变了", norm("mingtian kaihui ") == norm("mingtian kaihui"))
    check("连续空格算一个", norm("you  can try") == norm("you can try"))
    check("中间新加的空格算句子变了", norm("xi an") != norm("xian"))
    print(failed == 0 ? "全部通过" : "\(failed) 项没通过")
    exit(failed == 0 ? 0 : 1)
}

// 不联网、不读真实历史测「历史高频词」：去常用英文词、大小写合并、次数和个数上限、config.json 的两个设置。
// 用临时数据目录和合成句子：Mixime --terms-test
if CommandLine.arguments.contains("--terms-test") {
    let home = NSTemporaryDirectory() + "mixime-terms-test-\(getpid())"
    setenv("MIXIME_HOME", home, 1)
    try? FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: home) }
    var failed = 0
    func check(_ name: String, _ ok: Bool) {
        print((ok ? "✓ " : "✗ ") + name)
        if !ok { failed += 1 }
    }
    var texts: [String] = []
    func say(_ text: String, _ times: Int) { texts += Array(repeating: text, count: times) }
    say("the you can and with for that have will this from your", 30)
    say("I don't think it's there", 12)
    say("Brightdesk 的订单", 5)
    say("brightdesk 后台", 4)
    say("Quorvo 上架", 4)
    say("看一下 orders-service 和 deploy.sh", 6)
    say("GitHub 上的 issue", 2)
    say("github 链接", 2)
    say("foo 只出现两次", 2)
    say("ok 和 v2 太短", 9)
    var counter = TermCounter()
    texts.forEach { counter.add($0) }
    let top = counter.top(minCount: 3, limit: 80)
    let common = ["the", "you", "can", "and", "with", "for", "that", "have", "will", "this", "from", "your", "don",
                  "think", "there"]
    check("常用英文词都去掉了", !top.contains { common.contains($0.lowercased()) })
    check("Brightdesk / brightdesk 合并成一个，用常见的写法", top.filter { $0.lowercased() == "brightdesk" } == ["Brightdesk"])
    check("合并后次数最多的排第一", top.first == "Brightdesk")
    check("标识符照常保留", top.contains("orders-service") && top.contains("deploy.sh"))
    check("一样多时用带大写的写法（2+2 次合并后够 3 次）", top.contains("GitHub") && !top.contains("github"))
    check("不到 3 次的不要", !top.contains("foo"))
    check("3 个字母以下的不统计", !top.contains("ok") && !top.contains("v2"))
    check("至少 5 次时 Quorvo（4 次）不要", !counter.top(minCount: 5, limit: 80).contains("Quorvo"))
    check("个数上限", counter.top(minCount: 3, limit: 2) == ["Brightdesk", "orders-service"])
    check("上限 0 一个都不要", counter.top(minCount: 3, limit: 0).isEmpty)
    var many = TermCounter()
    for n in 0..<120 { for _ in 0..<(3 + n % 7) { many.add("Name\(n)x") } }
    check("最多 80 个", many.top(minCount: 3, limit: 80).count == 80)
    check("常用词表全是小写、3 个字母以上",
          TermCounter.commonEnglish.allSatisfy { $0 == $0.lowercased() && $0.count >= 3 })

    check("没写设置时：最多 80 个、至少 3 次",
          Settings.load().frequentTermsMax == 80 && Settings.load().frequentTermsMinCount == 3)
    try? #"{"frequent_terms_max": 10, "frequent_terms_min_count": 5}"#.write(to: Paths.config, atomically: true, encoding: .utf8)
    let s = Settings.load()
    check("config.json 里能改", s.frequentTermsMax == 10 && s.frequentTermsMinCount == 5)
    try? #"{"frequent_terms_max": -1, "frequent_terms_min_count": 0}"#.write(to: Paths.config, atomically: true, encoding: .utf8)
    check("填负数当 0 个、填 0 次当 1 次",
          Settings.load().frequentTermsMax == 0 && Settings.load().frequentTermsMinCount == 1)

    for t in texts { Store.shared.add(app: "测试", raw: "x", text: t, fixes: [], model: "test") }
    let fromDB = Store.shared.terms(frequentMinCount: 3, frequentMax: 80)
    check("从历史库读出来和直接统计一样", fromDB.terms == top && fromDB.fromHistory == top.count)
    check("历史库里上限 0 时不放", Store.shared.terms(frequentMinCount: 3, frequentMax: 0).fromHistory == 0)

    // 模型筛词（TermFilter）：用假的「模型」，不联网
    let filterURL = URL(fileURLWithPath: home).appendingPathComponent("term_filter_test.json")
    let filter = TermFilter(url: filterURL)
    check("没判过的先留着", filter.apply(["Brightdesk", "issue"]) == ["Brightdesk", "issue"])
    var asked: [[String]] = []
    let fakeModel: ([String]) async throws -> [String] = { words in
        asked.append(words)
        return words.filter { $0.first!.isUppercase || $0.contains("-") } + ["Invented"]
    }
    func runAndWait(_ f: TermFilter, _ words: [String], today: String, now: Date = Date(), fails: Bool = false,
                    ask: @escaping ([String]) async throws -> [String]) -> Bool {
        let sem = DispatchSemaphore(value: 0)
        let started = f.runIfDue(candidates: words, today: today, now: now, ask: ask, done: { sem.signal() })
        if started { _ = sem.wait(timeout: .now() + (fails ? 0.3 : 5)) }  // 失败时不会调 done
        Thread.sleep(forTimeInterval: 0.05)  // 等 finish 记完
        return started
    }
    check("第一次会问模型", runAndWait(filter, ["Brightdesk", "issue", "orders-service", "review"], today: "2026-12-11",
                                  ask: fakeModel))
    check("判完：留名字、去普通词", filter.apply(["Brightdesk", "issue", "orders-service", "review"]) == ["Brightdesk", "orders-service"])
    check("模型多给的词不算", filter.apply(["Invented"]) == ["Invented"] && filter.unjudged(["Invented"]) == ["Invented"])
    check("同一天不再问", !runAndWait(filter, ["Quorvo"], today: "2026-12-11", ask: fakeModel) && asked.count == 1)
    check("第二天只问新词", runAndWait(filter, ["Brightdesk", "issue", "Quorvo"], today: "2026-12-12", ask: fakeModel)
          && asked.last == ["Quorvo"])
    check("没有新词就不问", !runAndWait(filter, ["Brightdesk", "issue"], today: "2026-12-13", ask: fakeModel))
    check("判断存在文件里，重开还在", TermFilter(url: filterURL).apply(["Brightdesk", "issue", "Quorvo"]) == ["Brightdesk", "Quorvo"])
    let perms = (try? FileManager.default.attributesOfItem(atPath: filterURL.path)[.posixPermissions] as? Int) ?? 0
    check("文件权限 600", perms == 0o600)
    let failing = TermFilter(url: URL(fileURLWithPath: home).appendingPathComponent("term_filter_fail.json"))
    _ = runAndWait(failing, ["Brightdesk"], today: "2026-12-11", fails: true, ask: { _ in throw EngineError.badResponse("测试") })
    check("失败了不记判断", failing.unjudged(["Brightdesk"]) == ["Brightdesk"])
    check("失败后一小时内不重试", !runAndWait(failing, ["Brightdesk"], today: "2026-12-11", ask: fakeModel))
    check("一小时后再试", runAndWait(failing, ["Brightdesk"], today: "2026-12-11", now: Date().addingTimeInterval(3700),
                                 ask: fakeModel))
    check("解析：只认给过的词，大小写不论", (try? Engine.parseKept(#"{"keep": ["brightdesk", "New"]}"#, from: ["Brightdesk", "issue"]))
          == ["Brightdesk"])
    check("解析：包了一层 ``` 也行", (try? Engine.parseKept("```json\n{\"keep\": [\"issue\"]}\n```", from: ["issue"])) == ["issue"])
    check("解析：格式不对就报错，不当成全不要", (try? Engine.parseKept("好的", from: ["issue"])) == nil)
    filter.record(sent: ["deploy.sh"], kept: [], day: "2026-12-13")
    let viaStore = Store.shared.terms(frequentMinCount: 3, frequentMax: 80, filter: filter)
    check("词表里去掉了模型判过不留的", viaStore.terms == ["Brightdesk", "orders-service", "Quorvo", "GitHub"]
          && viaStore.candidates.contains("deploy.sh"))
    check("候选比上限多取", Store.shared.terms(frequentMinCount: 3, frequentMax: 2, filter: filter).candidates.count
          == top.count)
    check("没写设置时模型筛词是开的", { () -> Bool in
        try? "{}".write(to: Paths.config, atomically: true, encoding: .utf8)
        return Settings.load().filterTermsWithModel
    }())
    print(failed == 0 ? "全部通过" : "\(failed) 项没通过")
    exit(failed == 0 ? 0 : 1)
}

// 用真的模型筛一批（合成的）词，看留下哪些：Mixime --filter-terms Brightdesk issue orders-service …
// 用临时数据目录（用量不记进真实的历史库）；换模型：MIXIME_MODEL=claude-opus-5-5，MIXIME_EFFORT 不填时是 low
if let i = CommandLine.arguments.firstIndex(of: "--filter-terms"), i + 1 < CommandLine.arguments.count {
    let home = NSTemporaryDirectory() + "mixime-filter-cli"
    setenv("MIXIME_HOME", home, 1)
    try? FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    let env = ProcessInfo.processInfo.environment
    let config: [String: Any] = ["model": env["MIXIME_MODEL"] ?? "gpt-6-luna", "effort": env["MIXIME_EFFORT"] ?? "low"]
    try? JSONSerialization.data(withJSONObject: config).write(to: Paths.config)
    Engine.shared.refresh(force: true)
    let words = Array(CommandLine.arguments[(i + 1)...])
    let sem = DispatchSemaphore(value: 0)
    Task {
        do {
            let kept = try await Engine.shared.filterTerms(words)
            print("留下：" + kept.joined(separator: " "))
            print("去掉：" + words.filter { !kept.contains($0) }.joined(separator: " "))
        } catch {
            print("出错：\(error.localizedDescription)")
        }
        sem.signal()
    }
    sem.wait()
    print((try? String(contentsOf: Paths.log, encoding: .utf8))?.split(separator: "\n").last.map(String.init) ?? "")
    try? FileManager.default.removeItem(atPath: home)
    exit(0)
}

// 菜单里的每日上限选项：每个金额都有自己的处理函数（输入法菜单读不到 sender 的参数）：Mixime --budget-test
if CommandLine.arguments.contains("--budget-test") {
    let choices = MiximeInputController.budgetChoices, actions = MiximeInputController.budgetActions
    print("选项：" + choices.map { String(format: "$%.2f", $0) }.joined(separator: " / "))
    let ok = choices.count == actions.count && choices == choices.sorted() && choices.last == 5.0
        && actions.allSatisfy { MiximeInputController.instancesRespond(to: $0) } && Set(actions).count == actions.count
    print(ok ? "全部通过" : "没通过")
    exit(ok ? 0 : 1)
}

// 不装进系统看「abc」原样字母候选排第几：Mixime --order json app "gmail.com" [--learned]
// --learned：当作这串字母上次是按原样上屏的（不读历史库）。像输入法一样把字母交给 Rime（空格换成 '，标点不交），
// 用临时数据目录，不碰 ~/.mixime。只有 Rime 和本机规则，没有模型候选
if let i = CommandLine.arguments.firstIndex(of: "--order"), i + 1 < CommandLine.arguments.count {
    if ProcessInfo.processInfo.environment["MIXIME_HOME"] == nil {
        setenv("MIXIME_HOME", NSTemporaryDirectory() + "mixime-cli", 1)
    }
    let learned = CommandLine.arguments.contains("--learned")
    for typed in CommandLine.arguments[(i + 1)...] where typed != "--learned" {
        let session = Rime.shared.createSession()
        for scalar in typed.unicodeScalars {
            if scalar == " " {
                Rime.shared.processKey(session, Int32(UInt8(ascii: "'")))
            } else if !MiximeInputController.isSentencePunctuation(scalar) {
                Rime.shared.processKey(session, Int32(scalar.value))
            }
        }
        let rime = Rime.shared.state(session).candidates.map(\.text)
        let sentence = MiximeInputController.normalizedSentence(typed)  // 和输入法一样：句尾空格、连续空格不算
        let english = sentence.contains(" ") && English.isSentence(sentence) ? sentence : nil
        let raw = CandidateOrder.rawCandidate(sentence)
        let slots = CandidateOrder.slots(ai: nil, english: english, alt: nil, rime: rime, raw: raw, learned: learned)
        let shown = slots.enumerated().map { n, slot -> String in
            switch slot {
            case .raw: return "\(n + 1).[abc]\(sentence)"
            case .english: return "\(n + 1).[EN]\(sentence)"
            case .rime(let r): return "\(n + 1).\(rime[r])"
            case .ai, .aiAlt: return "\(n + 1).[AI]"
            }
        }
        let place = slots.firstIndex(of: .raw).map { "abc 第 \($0 + 1)" } ?? "abc 不显示"
        let why = raw.flatMap { RawRank.reason($0, learned: learned) } ?? "（不满足排第 2 的条件）"
        print("\(typed)\(learned ? " --learned" : "")：\(place)，\(why)\n    \(shown.joined(separator: "  "))")
    }
    fflush(stdout)
    _exit(0)  // Rime 的插件在进程正常收尾时会崩，直接结束
}

// 不装进系统也能看 Rime 的候选：Mixime --rime "haodemingtianjian"
// 用单独的临时数据目录，不碰 ~/.mixime/rime：和正在运行的输入法同时写同一个用户词库会把它写坏（2026-11-28 出过一次）
if let i = CommandLine.arguments.firstIndex(of: "--rime"), i + 1 < CommandLine.arguments.count {
    if ProcessInfo.processInfo.environment["MIXIME_HOME"] == nil {
        setenv("MIXIME_HOME", NSTemporaryDirectory() + "mixime-cli", 1)
    }
    let session = Rime.shared.createSession()
    for scalar in CommandLine.arguments[i + 1].unicodeScalars {
        Rime.shared.processKey(session, Int32(scalar.value))
    }
    let s = Rime.shared.state(session)
    print("input=\(s.input) preedit=\(s.preedit) selStart=\(s.selStart) confirmed=[\(s.confirmed)] pending=[\(s.pending)]")
    for (n, c) in s.candidates.enumerated() {
        print("  \(n + 1). \(c.text)\(c.comment.isEmpty ? "" : "  (\(c.comment))")")
    }
    // Rime 的插件在进程正常收尾时会崩（释放顺序问题），测试模式直接结束进程
    fflush(stdout)
    _exit(0)
}

installEditMenu()

// 开发用：不装进系统也能看设置窗口长什么样：Mixime --show-setup [install|welcome] [--png 文件]
// install：双击安装时的样子（别点「安装」）；welcome：装好后的设置窗口；--png：把窗口画成图片存下来就退出（不需要屏幕录制权限）
// 这样打开的窗口不会去启用输入法（previewOnly）
if let i = CommandLine.arguments.firstIndex(of: "--show-setup") {
    let a = CommandLine.arguments
    NSApplication.shared.setActivationPolicy(.accessory)
    SetupWindowController.shared.previewOnly = true
    let which = a.dropFirst(i + 1).first
    SetupWindowController.shared.show(which == "install" ? .install : which == "welcome" ? .welcome : .settings)
    if let p = a.firstIndex(of: "--png"), p + 1 < a.count {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            let ok = SetupWindowController.shared.snapshot(to: URL(fileURLWithPath: a[p + 1]))
            print(ok ? "已存：\(a[p + 1])" : "截图失败")
            exit(ok ? 0 : 1)
        }
    }
    NSApplication.shared.run()
    exit(0)
}

// 不在「输入法」文件夹里的这份不当输入法：它和装好的那份是同一个程序标识，它开着的时候系统不会去启动装好的那份，
// 切到 Mixime 也打不了字（2026-11-29 一台新电脑上出过：装完安装窗口一直开着；再次双击下载的那份时，以前的版本也会这样默默开着）
if !Installer.runningInstalledCopy {
    NSApplication.shared.setActivationPolicy(.accessory)
    if Installer.sameVersionInstalled {
        // 已经装了同一个版本：交给装好的那份显示设置窗口（它没在运行就启动它），自己退出
        Log.write("started \(Bundle.main.bundleURL.path) (not the installed copy): handing off to the installed copy")
        Installer.openInstalled { _ in exit(0) }
    } else {
        SetupWindowController.shared.show(.install)
        if CommandLine.arguments.contains("--click-install") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { SetupWindowController.shared.clickInstall() }
        }
    }
    NSApplication.shared.run()
    exit(0)
}

// 连接名用系统默认的「程序标识.Connection」。InputMethodKit（+[IMKServer connectionNameFor:]）只认内置白名单
// （只有苹果自家输入法）里的自定义 InputMethodConnectionName，其他的会被拒绝、改用这个默认名，日志里记一条
// 「Refusing connection name」。搜狗的也被拒绝，照样能用，所以这不是故障原因；0.9.9 起直接用默认名，不再写这个键
let connectionName = "\(Bundle.main.bundleIdentifier ?? "local.mixime.inputmethod.Mixime").Connection"
let server = IMKServer(name: connectionName, bundleIdentifier: Bundle.main.bundleIdentifier)
Log.write("started \(Bundle.main.bundleURL.path)" + (CommandLine.arguments.contains("--welcome") ? " (from the installer)" : ""))
Engine.shared.refresh(force: true)
// 只记能不能读到，不记内容。从终端（尤其是 Claude Code 的命令行）启动的进程常常读不到，以输入法自己记的这行为准
Log.write("keys readable: openai=\(KeyStore.read(.openai) != nil) claude=\(KeyStore.read(.claude) != nil)")
LoginItem.sync()     // 登录时启动（默认开，见 LoginItem.swift）
// 有沙盒的 App 各自存的输入法名单里没有 Mixime 的，删掉让它们重建（每个版本第一次启动时做一次，见 Installer 的说明）
DispatchQueue.global(qos: .utility).async { Installer.clearStaleCachesOncePerVersion() }
// 安装程序交过来的（--welcome），或者之后又双击了下载的那份：显示设置窗口
DistributedNotificationCenter.default().addObserver(forName: Installer.showWelcomeNotification, object: nil, queue: .main) { _ in
    SetupWindowController.shared.show(.welcome)
}
if CommandLine.arguments.contains("--welcome") {
    DispatchQueue.main.async { SetupWindowController.shared.show(.welcome) }
}
Rime.shared.start()  // 先把词库加载好，第一次按键不用等
exitWithoutDestructorsOnQuit()
English.warmUp()
NSApplication.shared.run()
