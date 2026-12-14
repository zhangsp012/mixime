import Foundation
import Security

struct Fix {
    let from: String
    let to: String
}

struct Conversion {
    let text: String
    let alt: String     // 模型不确定时给的第二种理解（同音词、他/她、AI 和「爱」……），很确定时为空
    let fixes: [Fix]
    let model: String
    let latencyMs: Double
}

/// 一次转换的上下文，对应 engine.InputContext。
struct InputContext {
    var app: String
    var history: String
    var beforeCursor: String
    var confirmed = ""  // 这一句里用户已经手动选好的开头，模型输出必须以它开头（提示词第 9 条）
    var afterCursor = ""  // 输入框里光标后面已有的文字（在句子中间插入时）
    var window = ""  // 当前窗口的标题（比如会话名、文件名）；没允许辅助功能权限或关掉了就是空
    var rimeTop = ""  // Rime 按词库拼出的整句首选，只发给强模型当参考（见 Settings.rimeHintModels）
}

enum EngineError: LocalizedError {
    case noKey(OSStatus)
    case http(Int, String)
    case badResponse(String)

    var errorDescription: String? {
        switch self {
        case .noKey(let status):
            return status == errSecUserCanceled || status == errSecAuthFailed
                ? "没有允许读取钥匙串里的 API key" : "还没有设置 API key（菜单里点「设置 API Key…」）"
        case .http(let code, let message):
            return "API 错误 \(code)：\(message)"
        case .badResponse(let why):
            return "结果解析失败：\(why)"
        }
    }
}

/// 设置：先用编译时从 engine.py 导出的默认值，再用 ~/.mixime/config.json 覆盖。
/// config.json 例子：{"model": "gpt-6-luna", "effort": "none", "ai_enabled": true}
/// 输入法菜单里的切换也是写这个文件。手动换模型时记得一起写 effort：gpt-6.2-sol 这类不支持 "none"，要写 "low"。
struct Settings {
    var model = "gpt-6-luna"
    var effort: String? = "none"
    var aiEnabled = true
    var debounceMs = 500
    var commitWaitMs = 1500
    var timeoutSeconds = 10.0
    var dailyBudgetUSD = 0.10  // 每天最多花多少；到了就暂停 AI 候选，第二天自动恢复（用户：输入法一天 10 美分以内合理）
    var shiftTogglesAscii = false  // Shift 单按切换中英文（雾凇拼音默认）。有英文识别和 AI 候选后用不着，默认关
    /// 这些 App 里输入法完全不介入（不转换、不记历史、不请求模型）：系统密码窗、登录窗口、钥匙串、密码管理器。
    /// 另外任何「安全输入」状态（密码框）也一律不介入。config.json 的 blocked_apps 可以再加
    var blockedApps: Set<String> = [
        "com.apple.SecurityAgent", "com.apple.loginwindow", "com.apple.keychainaccess", "com.apple.Passwords",
        "com.apple.ScreenSaver.Engine", "com.1password.1password", "com.agilebits.onepassword7",
        "com.agilebits.onepassword-osx", "com.bitwarden.desktop", "com.lastpass.LastPass", "com.dashlane.Dashlane",
    ]
    var contextBeforeChars = 200  // 给模型看光标前多少字
    var contextAfterChars = 80    // 给模型看光标后多少字（在句子中间插入时；紧挨着的一小段最有用，也省钱）
    // 提示词里的「历史高频词」：去掉常用英文词、大小写合并后，至少出现 frequentTermsMinCount 次的，最多 frequentTermsMax 个
    // （0 = 不放）。以前是 200 个，混进了 the、can、you 这类词（用户 2026-12-11 反馈）
    var frequentTermsMax = 80
    var frequentTermsMinCount = 3
    // 每天让模型把这些词再筛一遍（TermFilter.swift；用户 2026-12-11 要的，和写死的常用词表一起用）
    var filterTermsWithModel = true
    var readWindowTitle = true    // 读当前窗口的标题给模型（要辅助功能权限，见 WindowTitle.swift；用户 2026-11-28 定默认开）
    var launchAtLogin = true      // 登录时就启动 Mixime（见 LoginItem.swift；用户 2026-11-28 要求）
    /// 这些模型（按前缀）的请求里带上 Rime 的整句首选当参考。强模型会挑着用：terra 在难句上 58% → 100%，
    /// 测试集、留出集不退步；luna 会照抄 Rime 的错（测试集掉 8～13 个点），所以不给它（实验见 docs/DEVELOPMENT.md）
    var rimeHintModels = ["gpt-6.1-terra", "claude-sonnet", "claude-opus"]

    // 自动档（model 设成 "auto"）：短句用 luna，长句（原始字母 ≥ autoLongLetters）用 terra。
    // luna 的错大多出在长句里（同音词要靠上下文）；当天花费过了上限的 70% 就全部改用 luna，免得 AI 候选停掉
    var autoLongLetters = 24
    var autoShort = (model: "gpt-6-luna", effort: "low")
    var autoLong = (model: "gpt-6.1-terra", effort: "none")

    // 模型服务："openai"（官方服务，用上面的 model/effort：claude- 开头的发给 Claude，其余发给 OpenAI）
    // 或 "custom"（自己填的 OpenAI 兼容接口，比如公司内部网关）
    var provider = "openai"
    var customBaseURL = ""          // 例如 https://gateway.example.com/v1（不含 /chat/completions）
    var customAPIStyle = "chat"     // "chat"：Chat Completions（最通用）；"responses"：OpenAI Responses
    var customModel = ""
    var customEffort: String?       // 推理深度，不填就不传
    var customAuthHeader = "Authorization"  // 默认 Authorization: Bearer <key>；有的网关用 api-key: <key>
    var customPrices: (input: Double, cached: Double, output: Double)?  // 美元/百万 token，不填就按 terra 估算

    /// 当前设置下，这句话该发给哪个模型（自动档按长度挑，其余和 endpoint 一样）
    func endpoint(forLetters letters: Int, spentToday: Double) -> Endpoint {
        var ep = endpoint
        guard ep.keyKind == .openai, model == "auto" else { return ep }
        let long = letters >= autoLongLetters && spentToday < dailyBudgetUSD * 0.7
        (ep.model, ep.effort) = long ? (autoLong.model, autoLong.effort) : (autoShort.model, autoShort.effort)
        return ep
    }

    var endpoint: Endpoint {
        provider == "custom" && !customBaseURL.isEmpty && !customModel.isEmpty
            ? Endpoint(baseURL: customBaseURL, style: customAPIStyle, model: customModel, effort: customEffort,
                       authHeader: customAuthHeader, keyKind: .custom)
            : Self.official(model: model, effort: effort)
    }

    /// 官方服务：claude- 开头的走 Claude 的 Messages API（key 单独存），其余走 OpenAI 的 Responses API
    static func official(model: String, effort: String?) -> Endpoint {
        guard model.hasPrefix("claude-") else {
            return Endpoint(baseURL: "https://api.openai.com/v1", style: "responses", model: model, effort: effort,
                            authHeader: "Authorization", keyKind: .openai)
        }
        // Claude 的 effort 只有 low 往上，没有 GPT 的 none / minimal
        let claudeEffort = effort.flatMap { ["none", "minimal"].contains($0) ? nil : $0 } ?? "low"
        return Endpoint(baseURL: "https://api.anthropic.com/v1", style: "messages", model: model, effort: claudeEffort,
                        authHeader: "x-api-key", keyKind: .claude)
    }

    static func load() -> Settings {
        var s = Settings()
        let files = [Bundle.main.resourceURL?.appendingPathComponent("defaults.json"), Paths.config]
        for case let url? in files {
            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let v = obj["model"] as? String { s.model = v }
            if obj.keys.contains("effort") { s.effort = obj["effort"] as? String }  // 写 null 表示不传
            if let v = obj["debounce_ms"] as? Int { s.debounceMs = v }
            if let v = obj["commit_wait_ms"] as? Int { s.commitWaitMs = v }
            if let v = obj["timeout_s"] as? Double { s.timeoutSeconds = v }
            if let v = obj["ai_enabled"] as? Bool { s.aiEnabled = v }
            if let v = obj["daily_budget_usd"] as? Double { s.dailyBudgetUSD = v }
            if let v = obj["shift_toggles_ascii"] as? Bool { s.shiftTogglesAscii = v }
            if let v = obj["blocked_apps"] as? [String] { s.blockedApps.formUnion(v) }
            if let v = obj["context_before_chars"] as? Int { s.contextBeforeChars = v }
            if let v = obj["context_after_chars"] as? Int { s.contextAfterChars = v }
            if let v = obj["frequent_terms_max"] as? Int { s.frequentTermsMax = max(0, v) }
            if let v = obj["frequent_terms_min_count"] as? Int { s.frequentTermsMinCount = max(1, v) }
            if let v = obj["filter_terms_with_model"] as? Bool { s.filterTermsWithModel = v }
            if let v = obj["read_window_title"] as? Bool { s.readWindowTitle = v }
            if let v = obj["launch_at_login"] as? Bool { s.launchAtLogin = v }
            if let v = obj["rime_hint_models"] as? [String] { s.rimeHintModels = v }
            if let v = obj["auto_long_letters"] as? Int { s.autoLongLetters = v }
            if let v = obj["provider"] as? String { s.provider = v }
            if let v = obj["custom_base_url"] as? String { s.customBaseURL = v }
            if let v = obj["custom_api_style"] as? String { s.customAPIStyle = v }
            if let v = obj["custom_model"] as? String { s.customModel = v }
            if obj.keys.contains("custom_effort") { s.customEffort = obj["custom_effort"] as? String }
            if let v = obj["custom_auth_header"] as? String, !v.isEmpty { s.customAuthHeader = v }
            if let i = obj["custom_price_input"] as? Double, let c = obj["custom_price_cached"] as? Double,
               let o = obj["custom_price_output"] as? Double { s.customPrices = (i, c, o) }
        }
        return s
    }
}

/// 官方价格（美元 / 每百万 token）：OpenAI 是 2026-11-28 从价格页抄的，Claude 是 2026-11-29 的；价格变了要改这里。
/// 用来估算花费，以 OpenAI / Claude 后台的账单为准。
enum Pricing {
    static let table: [(prefix: String, input: Double, cached: Double, output: Double)] = [
        ("gpt-6.1-terra", 1.00, 0.05, 5.00),
        ("gpt-6-luna", 0.10, 0.01, 0.50),
        // 按前缀认：被安全分类器误拒时服务端会换别的模型回答（fallbacks），也按同一档估
        ("claude-opus", 4.00, 0.20, 20.00),
        ("claude-sonnet", 2.00, 0.10, 10.00),
        ("claude-haiku", 0.10, 0.01, 0.50),
    ]

    /// input 是总输入（含缓存命中和写进缓存的部分）。写缓存（只有 Claude 单独报）按输入价的 1.25 倍算（5 分钟缓存）。
    /// 自定义服务填了价格就用它；不认识的模型按 terra 的价格算，宁可高估。
    static func cost(model: String, input: Int, cached: Int, written: Int = 0, output: Int,
                     custom: (input: Double, cached: Double, output: Double)? = nil) -> Double {
        let p = custom.map { (prefix: "", input: $0.input, cached: $0.cached, output: $0.output) }
            ?? table.first(where: { model.hasPrefix($0.prefix) }) ?? table[0]
        return (Double(input - cached - written) * p.input + Double(written) * p.input * 1.25
                + Double(cached) * p.cached + Double(output) * p.output) / 1_000_000
    }

    /// 统一用美元：不到 1 毛钱时保留 4 位小数（$0.0074），否则 2 位（$0.25）
    static func format(_ usd: Double) -> String {
        usd < 0.1 ? String(format: "约 $%.4f", usd) : String(format: "约 $%.2f", usd)
    }
}

/// 一次请求发到哪里、怎么发
struct Endpoint {
    var baseURL: String
    var style: String          // "responses"、"chat" 或 "messages"（Claude）
    var model: String
    var effort: String?
    var authHeader: String
    var keyKind: KeyStore.Kind

    var host: String { URL(string: baseURL)?.host ?? baseURL }
}

/// 输入法菜单里可选的模型
struct ModelPreset {
    let title: String
    let model: String
    let effort: String
}

/// 调模型：OpenAI 官方走 Responses API（请求格式和 prototype/engine.py 的 OpenAIBackend 一样）；
/// Claude 走 Messages API（和 ClaudeBackend 一样；Swift 没有官方 SDK，直接发 HTTP）；
/// 自定义服务可以是 Responses 或 Chat Completions（公司网关、开源模型服务大多兼容后者）。
final class Engine {
    static let shared = Engine()

    /// 菜单里的名字：「名字：几个字」，不写价格和括号（用户 2026-11-29：格式太乱、废话太多）。价格和细节写在 README 里
    static let presets = [
        ModelPreset(title: "luna：快、便宜", model: "gpt-6-luna", effort: "low"),
        ModelPreset(title: "terra：更准", model: "gpt-6.1-terra", effort: "none"),
        ModelPreset(title: "自动：短句 luna，长句 terra", model: "auto", effort: "none"),
        // 评测（docs/DEVELOPMENT.md）：准确率和 terra 持平，难句比 Sonnet 好得多；p90 约 1.9 秒，每次约 $0.0013
        ModelPreset(title: "Claude Opus：最准，稍慢", model: "claude-opus-5-5", effort: "low"),
    ]

    /// 改设置：合并写进 ~/.mixime/config.json（保留里面其他的键），立即生效
    func updateConfig(_ changes: [String: Any]) {
        var obj = (try? Data(contentsOf: Paths.config))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        for (k, v) in changes { obj[k] = v }
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
            try? FileManager.default.createDirectory(at: Paths.dir, withIntermediateDirectories: true)
            try? data.write(to: Paths.config, options: .atomic)
        }
        refresh(force: true)
        Log.write("config \(changes.keys.sorted().joined(separator: ","))")
    }

    private(set) var settings = Settings.load()
    private let template: String
    private let schema: Any
    private var systemPrompt = ""
    private var builtAt = Date.distantPast
    private var loggedTermCounts = (-1, -1)
    private var apiKeys: [KeyStore.Kind: String] = [:]
    private let lock = NSLock()
    private let session: URLSession

    private init() {
        let res = Bundle.main.resourceURL
        template = res.flatMap { try? String(contentsOf: $0.appendingPathComponent("system_prompt.txt"), encoding: .utf8) } ?? ""
        schema = res.flatMap { try? Data(contentsOf: $0.appendingPathComponent("output_schema.json")) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? [String: Any]()
        let config = URLSessionConfiguration.ephemeral  // 不存 cookie 和缓存
        config.timeoutIntervalForRequest = 10
        session = URLSession(configuration: config)
        if template.isEmpty { Log.write("engine: system_prompt.txt missing") }
    }

    /// 切到这个输入法时调用：重新读设置和词表（最多一分钟一次），词表变了提示词才会变。
    func refresh(force: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        guard force || Date().timeIntervalSince(builtAt) > 60 else { return }
        settings = Settings.load()
        let filter = settings.filterTermsWithModel ? TermFilter.shared : nil
        let (terms, fromHistory, candidates) = Store.shared.terms(frequentMinCount: settings.frequentTermsMinCount,
                                                                  frequentMax: settings.frequentTermsMax, filter: filter)
        systemPrompt = template.replacingOccurrences(of: "{terms}",
                                                     with: terms.isEmpty ? "（无）" : terms.joined(separator: "\n"))
        builtAt = Date()
        // 只记个数，不记词
        if (terms.count, fromHistory) != loggedTermCounts {
            loggedTermCounts = (terms.count, fromHistory)
            Log.write("terms: \(terms.count) in prompt, \(fromHistory) from history"
                      + " (min \(settings.frequentTermsMinCount), max \(settings.frequentTermsMax)"
                      + (filter == nil ? "" : ", model-judged \(filter!.judgedCount)") + ")")
        }
        // 每天一次让模型筛还没判过的词；判完马上重建提示词。关了 AI 候选时不筛
        if let filter, settings.aiEnabled {
            filter.runIfDue(candidates: candidates, ask: { [weak self] words in
                guard let self else { return words }
                if self.overBudgetToday() { throw EngineError.badResponse("已到每日上限") }
                return try await self.filterTerms(words)
            }, done: { [weak self] in self?.refresh(force: true) })
        }
    }

    /// 单独一把锁：钥匙串弹窗等你点允许时可能卡住好几秒，不能挡住主线程上的 refresh
    private let keyLock = NSLock()

    /// 设置窗口里换了或删了 key 之后调用：重新（不弹窗地）读一次
    func forgetKey() {
        keyLock.lock()
        apiKeys = [:]
        lastMiss = [:]
        keyLock.unlock()
        _ = try? key(settings.endpoint.keyKind)
    }

    /// 当前模型服务有没有能用的 key（不弹窗）。没有时不请求模型，候选条上提示去菜单里设置
    var keyAvailable: Bool { (try? key(settings.endpoint.keyKind)) != nil }

    private var lastMiss: [KeyStore.Kind: Date] = [:]  // 上次没读到 key 的时间：30 秒内不重复去钥匙串查

    private func key(_ kind: KeyStore.Kind) throws -> String {
        keyLock.lock(); defer { keyLock.unlock() }
        if let k = apiKeys[kind] { return k }
        if let miss = lastMiss[kind], Date().timeIntervalSince(miss) < 30 { throw EngineError.noKey(errSecItemNotFound) }
        // 命令行 --test 时可以用环境变量；输入法正常运行时没有环境变量，走钥匙串
        let envName = [KeyStore.Kind.openai: "OPENAI_API_KEY", .claude: "ANTHROPIC_API_KEY"][kind] ?? "MIXIME_CUSTOM_API_KEY"
        if let env = ProcessInfo.processInfo.environment[envName], !env.isEmpty {
            apiKeys[kind] = env
            return env
        }
        // 不弹窗地读输入法自己存的那条；读不到就算了（不要反复弹窗）
        guard let k = KeyStore.read(kind) else {
            lastMiss[kind] = Date()
            throw EngineError.noKey(errSecItemNotFound)
        }
        apiKeys[kind] = k
        return k
    }

    /// 对应 Converter.blocks：前一块变化慢（场景、历史），后一块每次都变（光标前文字、原始按键）。
    private func blocks(raw: String, ctx: InputContext, rimeHint: Bool) -> (String, String) {
        let history = ctx.history.trimmingCharacters(in: .whitespacesAndNewlines)
        let before = ctx.beforeCursor.trimmingCharacters(in: .whitespacesAndNewlines)
        let names = Text.recentNames([ctx.window, ctx.history, ctx.beforeCursor])
        let scene = [ctx.app, ctx.window].filter { !$0.isEmpty }.joined(separator: " · ")  // 同 engine.InputContext.scene
        var slow = "场景：\(scene.isEmpty ? "（未知）" : scene)\n\n"
            + "最近的输入记录（按时间顺序，越往后越新）：\n\(history.isEmpty ? "（无）" : history)"
        if !names.isEmpty {
            slow += "\n\n最近提到的名字（拼写以这里为准）：\(names.joined(separator: "、"))"
        }
        let after = ctx.afterCursor.trimmingCharacters(in: .whitespacesAndNewlines)
        // 和原型 engine.Converter.blocks 一字不差。有前文时说清楚它已经在输入框里（luna 会把没说完的前文重写一遍，
        // 抄前文 9/36 → 4/36），没有前文时和以前一样；剩下的由 convert 里的 Text.stripEchoedContext 去掉
        let fast = (before.isEmpty ? "输入框里光标前已有的文字：（无）\n\n"
                    : "输入框里光标前已有的文字（已经在输入框里，你的结果接在它后面，不要重复）：\(before)\n\n")
            + (after.isEmpty ? "" : "输入框里光标后已有的文字（你的结果插在它前面，不要重复）：\(after)\n\n")
            + (ctx.confirmed.isEmpty ? "" : "用户已经选好的开头：\(ctx.confirmed)\n\n")
            // 和原型 engine.Converter.blocks 的 rime_top 那一行一字不差
            + (rimeHint && !ctx.rimeTop.isEmpty
               ? "本地输入法按词库给的首选（把所有字母都当拼音拼的，混英文或打错字时会错，只供参考）：\(ctx.rimeTop)\n\n" : "")
            + "<raw>\(raw)</raw>"
        return (slow, fast)
    }

    private func snapshot() -> (Settings, String) {
        lock.lock(); defer { lock.unlock() }
        return (settings, systemPrompt)
    }

    /// 今天的估算花费已经到了每日上限
    func overBudgetToday() -> Bool {
        Store.shared.usage(since: Calendar.current.startOfDay(for: Date())).cost >= settings.dailyBudgetUSD
    }

    /// endpoint、key 不给就用当前设置（设置窗口里「测试连接」会传还没保存的值）
    func convert(raw: String, ctx: InputContext, endpoint: Endpoint? = nil, key givenKey: String? = nil) async throws -> Conversion {
        let (settings, system) = snapshot()
        let letters = raw.filter { $0.isLetter && $0.isASCII }.count
        let spent = settings.model == "auto"
            ? Store.shared.usage(since: Calendar.current.startOfDay(for: Date())).cost : 0
        let ep = endpoint ?? settings.endpoint(forLetters: letters, spentToday: spent)
        let apiKey = try givenKey ?? key(ep.keyKind)
        let rimeHint = settings.rimeHintModels.contains { ep.model.hasPrefix($0) }
        let (slow, fast) = blocks(raw: raw, ctx: ctx, rimeHint: rimeHint)
        let start = Date()
        let (obj, text, usage): ([String: Any], String, Usage)
        switch ep.style {
        case "chat": (obj, text, usage) = try await chatCompletions(ep, apiKey, system, slow + "\n\n" + fast, settings.timeoutSeconds)
        case "messages": (obj, text, usage) = try await messages(ep, apiKey, system, slow, fast, settings.timeoutSeconds)
        default: (obj, text, usage) = try await responses(ep, apiKey, system, slow, fast, settings.timeoutSeconds)
        }
        let latency = Date().timeIntervalSince(start) * 1000
        let model = obj["model"] as? String ?? ep.model
        let customPrices = ep.keyKind == .custom ? settings.customPrices : nil
        let cost = Pricing.cost(model: model, input: usage.input, cached: usage.cached, written: usage.written,
                                output: usage.output, custom: customPrices)
        Store.shared.addUsage(model: model, input: usage.input, cached: usage.cached, output: usage.output, cost: cost)
        Log.write("ok \(Int(latency))ms model=\(model) in=\(usage.input) cached=\(usage.cached)"
                  + (usage.written > 0 ? " written=\(usage.written)" : "")
                  + " out=\(usage.output) cost=\(String(format: "%.6f", cost))")
        let (resultText, alt, fixes) = Self.parseResult(text)
        // 模型偶尔把输入框里已有的字也写进结果，去掉（不记内容，只记去掉了几个字）
        let lastHistory = ctx.history.split(separator: "\n").last.map(String.init) ?? ""
        func clean(_ s: String) -> String {
            let tidy = Text.tidySpacing(s)
            let out = Text.stripEchoedContext(tidy, raw: raw, before: ctx.beforeCursor, lastHistory: lastHistory,
                                              after: ctx.afterCursor)
            if out != tidy { Log.write("ai output: dropped \(tidy.count - out.count) chars already in the input box") }
            return out
        }
        return Conversion(text: clean(resultText), alt: alt.isEmpty ? "" : clean(alt), fixes: fixes,
                          model: model, latencyMs: latency)
    }

    /// 词表筛选（TermFilter）用的提示词：只给词，不给句子
    static let termFilterPrompt = """
    你在帮一个中英混输输入法整理词表。用户打字时，纠错模型会拿到这张词表，用来认出用户常打的、它自己可能不认识或容易拼错的名字。

    用户消息里每行一个词，是从用户的输入历史里统计出来的英文词和标识符。挑出值得放进词表的：
    - 产品、App、公司、服务、项目、模型的名字（例如 Figma、Jira、orders-service）
    - 人名、地名
    - 代码标识符、文件名、缩写、特殊拼写（例如 getUserById、deploy.sh、k8s）
    - 行业或公司内部的术语

    不要普通英文单词，不管多常见（例如 issue、review、meeting、build）：纠错模型本来就认识。
    普通单词如果在这里明显是名字（首字母大写的产品名，例如 Notion、Slack），要留下。拿不准的留下。

    输出 JSON：{"keep": [...]}，只放要留下的词，照原样抄写，不要改写，不要加新词。
    """
    static let termFilterSchema: [String: Any] = [
        "type": "object",
        "properties": ["keep": ["type": "array", "items": ["type": "string"]]],
        "required": ["keep"],
        "additionalProperties": false,
    ]

    /// 用当前的模型服务筛一批词（自动档用 luna），返回要留下的（只从给的词里挑，大小写不论）。花费照常记进用量
    func filterTerms(_ words: [String]) async throws -> [String] {
        let (settings, _) = snapshot()
        let ep = settings.endpoint(forLetters: 0, spentToday: 0)
        let apiKey = try key(ep.keyKind)
        let user = words.joined(separator: "\n")
        let system = Self.termFilterPrompt
        let schema = Self.termFilterSchema
        let start = Date()
        let (obj, text, usage): ([String: Any], String, Usage)
        switch ep.style {
        case "chat": (obj, text, usage) = try await chatCompletions(ep, apiKey, system, user, 30, schema: schema,
                                                                    schemaName: "mixime_terms")
        case "messages": (obj, text, usage) = try await messages(ep, apiKey, system, user, "", 30, schema: schema)
        default: (obj, text, usage) = try await responses(ep, apiKey, system, user, "", 30, schema: schema,
                                                          schemaName: "mixime_terms", cacheKey: "mixime-terms")
        }
        let model = obj["model"] as? String ?? ep.model
        let cost = Pricing.cost(model: model, input: usage.input, cached: usage.cached, written: usage.written,
                                output: usage.output, custom: ep.keyKind == .custom ? settings.customPrices : nil)
        Store.shared.addUsage(model: model, input: usage.input, cached: usage.cached, output: usage.output, cost: cost)
        let kept = try Self.parseKept(text, from: words)
        Log.write("terms filter: sent \(words.count), kept \(kept.count), \(Int(Date().timeIntervalSince(start) * 1000))ms"
                  + " model=\(model) in=\(usage.input) out=\(usage.output) cost=\(String(format: "%.6f", cost))")
        return kept
    }

    /// {"keep": [...]} 里、而且在 words 里的词（大小写不论，返回 words 里的写法）。不是这个格式就抛错，免得把词全当成不要
    static func parseKept(_ content: String, from words: [String]) throws -> [String] {
        var candidates = [content]
        if let open = content.firstIndex(of: "{"), let close = content.lastIndex(of: "}"), open < close {
            candidates.append(String(content[open...close]))
        }
        for c in candidates {
            if let parsed = (try? JSONSerialization.jsonObject(with: Data(c.utf8))) as? [String: Any],
               let keep = parsed["keep"] as? [String] {
                let wanted = Set(keep.map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
                return words.filter { wanted.contains($0.lowercased()) }
            }
        }
        throw EngineError.badResponse("词表筛选的结果不是 {\"keep\": [...]}")
    }

    /// input 是总输入（含 cached 和 written）；written 是这次新写进缓存的（只有 Claude 单独报，OpenAI 记 0）
    private typealias Usage = (input: Int, cached: Int, written: Int, output: Int)

    // 自定义服务试出来的写法记下来，后面的请求直接用，不用每次先失败一次
    private var chatTokenParam = "max_tokens"
    private var chatFormatStart = 0
    private var chatProbedFor = ""

    private func post(_ ep: Endpoint, _ path: String, _ key: String, _ body: [String: Any],
                      _ timeout: Double, headers: [String: String] = [:]) async throws -> (Int, [String: Any]) {
        let base = ep.baseURL.hasSuffix("/") ? String(ep.baseURL.dropLast()) : ep.baseURL
        guard let url = URL(string: base + path) else { throw EngineError.badResponse("接口地址不对：\(ep.baseURL)") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue(ep.authHeader.lowercased() == "authorization" ? "Bearer \(key)" : key,
                         forHTTPHeaderField: ep.authHeader)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, obj)
    }

    private static func errorMessage(_ obj: [String: Any], _ code: Int) -> String {
        (obj["error"] as? [String: Any])?["message"] as? String ?? obj["error"] as? String ?? "HTTP \(code)"
    }

    /// Chat Completions：不支持 json_schema 的网关，自动降级成 json_object、再降级成不限格式
    private func chatCompletions(_ ep: Endpoint, _ key: String, _ system: String, _ user: String,
                                 _ timeout: Double, schema: Any? = nil,
                                 schemaName: String = "mixime_result") async throws -> ([String: Any], String, Usage) {
        let probeKey = ep.baseURL + "|" + ep.model
        if chatProbedFor != probeKey { chatTokenParam = "max_tokens"; chatFormatStart = 0; chatProbedFor = probeKey }
        var body: [String: Any] = [
            "model": ep.model,
            "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
            chatTokenParam: 2048,
        ]
        if let effort = ep.effort { body["reasoning_effort"] = effort }
        let formats: [[String: Any]?] = [
            ["type": "json_schema", "json_schema": ["name": schemaName, "schema": schema ?? self.schema, "strict": true]],
            ["type": "json_object"],
            nil,
        ]
        var lastError = EngineError.badResponse("没有结果")
        var formatIndex = chatFormatStart
        while formatIndex < formats.count {
            body["response_format"] = formats[formatIndex]
            let (code, obj) = try await post(ep, "/chat/completions", key, body, timeout)
            if code == 400 {
                let message = Self.errorMessage(obj, code)
                lastError = .http(code, message)
                // OpenAI 的新模型要 max_completion_tokens，很多网关只认 max_tokens：报这个错就换一个参数名再试
                if message.contains("max_tokens"), let n = body.removeValue(forKey: "max_tokens") {
                    body["max_completion_tokens"] = n
                    chatTokenParam = "max_completion_tokens"
                    continue
                }
                formatIndex += 1  // 不支持这种输出格式：降级再试
                continue
            }
            guard code == 200 else { throw EngineError.http(code, Self.errorMessage(obj, code)) }
            chatFormatStart = formatIndex
            let message = ((obj["choices"] as? [[String: Any]])?.first?["message"]) as? [String: Any] ?? [:]
            if let refusal = message["refusal"] as? String, !refusal.isEmpty { throw EngineError.badResponse("模型拒绝了这次请求") }
            var content = message["content"] as? String ?? ""
            if let parts = message["content"] as? [[String: Any]] {
                content = parts.compactMap { $0["text"] as? String }.joined()
            }
            let u = obj["usage"] as? [String: Any]
            let cached = (u?["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int ?? 0
            return (obj, content, (u?["prompt_tokens"] as? Int ?? 0, cached, 0, u?["completion_tokens"] as? Int ?? 0))
        }
        throw lastError
    }

    private func responses(_ ep: Endpoint, _ key: String, _ system: String, _ slow: String, _ fast: String,
                           _ timeout: Double, schema: Any? = nil, schemaName: String = "mixime_result",
                           cacheKey: String = "mixime") async throws -> ([String: Any], String, Usage) {
        var body: [String: Any] = [
            "model": ep.model,
            "instructions": system,
            "input": [["role": "user", "content": [slow, fast].filter { !$0.isEmpty }.map {
                ["type": "input_text", "text": $0]
            }]],
            "text": ["format": ["type": "json_schema", "name": schemaName, "schema": schema ?? self.schema, "strict": true]],
            "max_output_tokens": 2048,
            "store": false,                // 不在 OpenAI 那边保存这次对话
            "prompt_cache_key": cacheKey,
        ]
        if let effort = ep.effort { body["reasoning"] = ["effort": effort] }
        let (code, obj) = try await post(ep, "/responses", key, body, timeout)
        guard code == 200 else { throw EngineError.http(code, Self.errorMessage(obj, code)) }
        if obj["status"] as? String == "incomplete" {
            let reason = (obj["incomplete_details"] as? [String: Any])?["reason"] as? String ?? "?"
            throw EngineError.badResponse("输出不完整（\(reason)）")
        }
        var output = ""
        for item in obj["output"] as? [[String: Any]] ?? [] where item["type"] as? String == "message" {
            for part in item["content"] as? [[String: Any]] ?? [] {
                if part["type"] as? String == "refusal" { throw EngineError.badResponse("模型拒绝了这次请求") }
                if part["type"] as? String == "output_text" { output += part["text"] as? String ?? "" }
            }
        }
        let u = obj["usage"] as? [String: Any]
        let cached = (u?["input_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int ?? 0
        return (obj, output, (u?["input_tokens"] as? Int ?? 0, cached, 0, u?["output_tokens"] as? Int ?? 0))
    }

    /// Claude 的接口版本，和原型用的 anthropic SDK（2.14.0）发的一样
    static let anthropicVersion = "2026-10-21"
    /// 被安全分类器误拒时由服务端换模型重试（fallbacks: "default"），要带这个 beta
    static let fallbackBeta = "server-side-fallback-2026-07-01"

    /// Claude：请求和 prototype/engine.py 的 ClaudeBackend.build_request 一样（MODEL_PROFILES 也照搬）。
    /// 系统提示词和变化慢的那块都标了缓存（Claude 的缓存要自己标，最少 512 token）
    private func messages(_ ep: Endpoint, _ key: String, _ system: String, _ slow: String, _ fast: String,
                          _ timeout: Double, schema: Any? = nil) async throws -> ([String: Any], String, Usage) {
        var content: [[String: Any]] = [["type": "text", "text": slow, "cache_control": ["type": "ephemeral"]]]
        if !fast.isEmpty { content.append(["type": "text", "text": fast]) }
        var body: [String: Any] = [
            "model": ep.model,
            "max_tokens": 2048,
            "system": [["type": "text", "text": system, "cache_control": ["type": "ephemeral"]]],
            "messages": [["role": "user", "content": content]],
            "output_config": ["effort": ep.effort ?? "low", "format": ["type": "json_schema", "schema": schema ?? self.schema]],
        ]
        var headers = ["anthropic-version": Self.anthropicVersion]
        // 思考：Opus 5.5 关不掉，不传（effort low 时基本不思考，输出约 20 个 token）；Sonnet 5.5 用 between_tools 关；Haiku 用 disabled
        if ep.model.hasPrefix("claude-sonnet") { body["thinking"] = ["type": "between_tools"] }
        if ep.model.hasPrefix("claude-haiku") {
            body["thinking"] = ["type": "disabled"]  // Haiku 不支持 fallbacks
        } else {
            body["fallbacks"] = "default"
            headers["anthropic-beta"] = Self.fallbackBeta
        }
        let (code, obj) = try await post(ep, "/messages", key, body, timeout, headers: headers)
        guard code == 200 else { throw EngineError.http(code, Self.errorMessage(obj, code)) }
        switch obj["stop_reason"] as? String {
        case "refusal": throw EngineError.badResponse("模型拒绝了这次请求")
        case "max_tokens": throw EngineError.badResponse("输出被截断（max_tokens）")
        default: break
        }
        // 回来的内容里可能先有思考块（不显示内容）或换模型的记录，取文字那块
        let blocks = obj["content"] as? [[String: Any]] ?? []
        guard let text = blocks.first(where: { $0["type"] as? String == "text" })?["text"] as? String else {
            throw EngineError.badResponse("响应里没有文字")
        }
        let u = obj["usage"] as? [String: Any] ?? [:]
        let read = u["cache_read_input_tokens"] as? Int ?? 0
        let written = u["cache_creation_input_tokens"] as? Int ?? 0
        return (obj, text, ((u["input_tokens"] as? Int ?? 0) + read + written, read, written, u["output_tokens"] as? Int ?? 0))
    }

    /// 模型回来的内容：正常是 {"text": ...}；有的服务会包一层 ``` 或前后加话，尽量把 JSON 抠出来；实在不是 JSON 就整段当结果
    static func parseResult(_ content: String) -> (String, String, [Fix]) {
        var candidates = [content]
        if let open = content.firstIndex(of: "{"), let close = content.lastIndex(of: "}"), open < close {
            candidates.append(String(content[open...close]))
        }
        for c in candidates {
            if let parsed = (try? JSONSerialization.jsonObject(with: Data(c.utf8))) as? [String: Any],
               let text = parsed["text"] as? String {
                let fixes = (parsed["fixes"] as? [[String: Any]] ?? []).compactMap { f -> Fix? in
                    guard let a = f["from"] as? String, let b = f["to"] as? String else { return nil }
                    return Fix(from: a, to: b)
                }
                return (text, parsed["alt"] as? String ?? "", fixes)
            }
        }
        return (content.trimmingCharacters(in: .whitespacesAndNewlines), "", [])
    }
}
