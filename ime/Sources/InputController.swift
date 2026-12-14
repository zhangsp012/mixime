import Carbon
import Cocoa
import InputMethodKit

/// 雾凇拼音（Rime）+ 大模型。打字实时出候选、数字选词、翻页、Shift 切中英。
/// 停顿后把整句交给大模型，结果回来就成为第 1 个候选（带 AI 标记），Rime 原来的候选顺延。
/// 中英混打：打字过程中空格只是分隔符（交给 Rime 时换成音节分隔符 '，给模型时还原成空格），不上屏。
/// 回车、数字 1 上屏第 1 个候选；2–9 选其他候选；Shift+回车上屏原始字母（带空格）。
/// 手动选过一部分词以后：选定的部分原样保留、当作上下文，只把剩下的拼音交给模型。
@objc(MiximeInputController)
final class MiximeInputController: IMKInputController {
    private static let panel = CandidatePanel()
    private static var lastSkipLog = Date.distantPast
    /// 最近一次读到的窗口标题（菜单里显示「上次读到」，让你知道发给模型的是什么）和有没有权限（变了才记日志）
    private static var lastTitle = ""
    private static var lastTitleTrusted: Bool?

    private var session: RimeSessionId = 0
    private var state = Rime.State()
    private var appName = ""
    private var beforeCursor = ""
    /// 当前窗口的标题（每句开头在后台读一次）；titleGeneration 用来丢掉上一句读回来的过时结果
    private var windowTitle = ""
    private var titleGeneration = 0

    // 大模型
    /// key：原始字母 + 选定位置，任何一个变了结果就作废。
    /// full：模型给的整句（上屏用）；shown：候选条上显示的部分（选过词时只显示已选部分之后的）；
    /// altFull / altShown：模型不确定时给的第二种理解，没有就是空
    private typealias AIResult = (key: String, full: String, shown: String, altFull: String, altShown: String, conversion: Conversion)
    private var ai: AIResult?
    /// 最近的模型结果（内存里，约 50 条、5 分钟），回到打过的同一句话时直接用，见 AICache
    private static let aiCache = AICache()
    private var aiHighlighted = true   // 第 1 个候选（AI 或 EN）是否高亮；↓→ 移到 Rime 候选后为 false
    private var inFlightKey: String?
    /// 本机判断出是一整句英文时，原文就是第 1 个候选（EN 标记），不用等模型
    private var english: String?
    /// 你实际打的每个字符。inRime：Rime 有没有看到它——字母、空格（交给 Rime 时是 '）、撇号会交给 Rime；
    /// 打字过程中的标点（? , . - _ 等）只留在这里、不交给 Rime，免得 Rime 把它当成「标点上屏」把前面按拼音上屏
    private var typed: [(ch: Character, inRime: Bool)] = []
    private var typedChar: Character?  // 这次按键打出的字符（feed 之前设置）
    /// 光标后面已有的文字（在一句话中间插入时，后文也给模型参考）
    private var afterCursor = ""

    /// 这一句的键：整句（去掉句尾空格、连续空格算一个）+ 选定位置。变了旧的模型结果就作废、重新等停顿；
    /// 只在句尾多打了空格、或者多打了一个连着的空格时不算变（0.9.19），中间新加的空格算（xian 和 xi an 意思不同）
    private var currentKey: String { "\(aiSentence)\u{1}\(state.selStart)" }
    private var requestTask: Task<Void, Never>?
    private var debounce: Timer?

    private var lastFlags: NSEvent.ModifierFlags = []
    private var waitingToCommit = false
    private var commitDeadline: Timer?
    private let noReplacement = NSRange(location: NSNotFound, length: 0)

    deinit {
        if session != 0 { Rime.shared.destroy(session) }
    }

    private func ensureSession() -> RimeSessionId {
        if session == 0 { session = Rime.shared.createSession() }
        // 不用 Shift 切中英时，保证一直是中文模式（以前切到英文的也切回来）
        if !Engine.shared.settings.shiftTogglesAscii && Rime.shared.isAsciiMode(session) {
            Rime.shared.setOption(session, "ascii_mode", false)
        }
        return session
    }

    override func recognizedEvents(_ sender: Any!) -> Int {
        Int(NSEvent.EventTypeMask.keyDown.rawValue | NSEvent.EventTypeMask.flagsChanged.rawValue)
    }

    override func activateServer(_ sender: Any!) {
        super.activateServer(sender)
        Engine.shared.refresh()
        _ = ensureSession()
    }

    override func deactivateServer(_ sender: Any!) {
        if let client = sender as? IMKTextInput { commitBest(client) }
        Self.panel.hide()
        super.deactivateServer(sender)
    }

    /// 系统要求结束编码（点到别处、切换 App 等）：上屏当前第 1 个候选
    override func commitComposition(_ sender: Any!) {
        if let client = sender as? IMKTextInput { commitBest(client) }
    }

    // MARK: - 菜单栏里的输入法菜单（选中 Mixime 时点「混」字图标）

    override func menu() -> NSMenu! {
        let menu = NSMenu(title: "Mixime")
        let settings = Engine.shared.settings
        let actions = [#selector(useLuna), #selector(useTerra), #selector(useAuto), #selector(useOpus)]
        let official = settings.provider != "custom"
        for (preset, action) in zip(Engine.presets, actions) {
            let item = NSMenuItem(title: preset.title, action: action, keyEquivalent: "")
            item.target = self
            item.state = official && settings.model == preset.model ? .on : .off
            menu.addItem(item)
        }
        if !settings.customModel.isEmpty && !settings.customBaseURL.isEmpty {
            let item = NSMenuItem(title: "自定义：\(settings.customModel)（\(URL(string: settings.customBaseURL)?.host ?? settings.customBaseURL)）",
                                  action: #selector(useCustom), keyEquivalent: "")
            item.target = self
            item.state = official ? .off : .on
            menu.addItem(item)
        }
        if official && !Engine.presets.contains(where: { $0.model == settings.model }) {
            let item = NSMenuItem(title: "当前：\(settings.model)（config.json 里设置的）", action: nil, keyEquivalent: "")
            item.state = .on
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let toggle = NSMenuItem(title: "AI 候选", action: #selector(toggleAI), keyEquivalent: "")
        toggle.target = self
        toggle.state = settings.aiEnabled ? .on : .off
        menu.addItem(toggle)

        // 窗口标题（要辅助功能权限）：开着但没权限时提示去开；有权限时显示上次读到的，知道发给模型的是什么
        let titleItem = NSMenuItem(title: "读取窗口标题", action: #selector(toggleWindowTitle), keyEquivalent: "")
        titleItem.target = self
        titleItem.state = settings.readWindowTitle ? .on : .off
        menu.addItem(titleItem)
        if settings.readWindowTitle {
            if !WindowTitle.trusted {
                let ask = NSMenuItem(title: "⚠ 还没允许读取窗口标题，点这里去开「辅助功能」权限…",
                                     action: #selector(askWindowTitlePermission), keyEquivalent: "")
                ask.target = self
                menu.addItem(ask)
            } else {
                let shown = Self.lastTitle.isEmpty ? "（无）" : String(Self.lastTitle.prefix(40))
                menu.addItem(NSMenuItem(title: "    上次读到：\(shown)", action: nil, keyEquivalent: ""))
            }
        }

        let loginItem = NSMenuItem(title: "登录时启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = settings.launchAtLogin && LoginItem.isEnabled ? .on : .off
        menu.addItem(loginItem)

        let missing = settings.endpoint.keyKind == .claude ? "⚠ 还没设置 Claude API Key，点这里设置…" : "⚠ 还没设置 API Key，点这里设置…"
        let keyItem = NSMenuItem(title: Engine.shared.keyAvailable ? "设置（API Key、模型服务）…" : missing,
                                 action: #selector(openSettings), keyEquivalent: "")
        keyItem.target = self
        menu.addItem(keyItem)

        // 花费（按 token 数和官方价格估算，以 OpenAI 后台账单为准）
        menu.addItem(.separator())
        let calendar = Calendar.current
        let today = Store.shared.usage(since: calendar.startOfDay(for: Date()))
        let month = Store.shared.usage(since: calendar.dateInterval(of: .month, for: Date())?.start ?? Date())
        for line in ["今天：\(today.requests) 次请求，\(Pricing.format(today.cost))",
                     "本月：\(month.requests) 次请求，\(Pricing.format(month.cost))",
                     Engine.shared.overBudgetToday()
                        ? String(format: "已到每日上限 $%.2f，AI 候选暂停到明天（可以在下面调高）", settings.dailyBudgetUSD)
                        : String(format: "每日上限 $%.2f：", settings.dailyBudgetUSD)] {
            menu.addItem(NSMenuItem(title: line, action: nil, keyEquivalent: ""))
        }
        // 每日上限：点一下就换（config.json 的 daily_budget_usd 也能填任意数）
        var budgets = Self.budgetChoices
        if !budgets.contains(where: { abs($0 - settings.dailyBudgetUSD) < 0.0001 }) {
            budgets.append(settings.dailyBudgetUSD)
            budgets.sort()
        }
        for value in budgets {
            // 每个金额一个处理函数：输入法菜单回调时传来的不是 NSMenuItem 本身，读不到 representedObject / tag
            let action = Self.budgetChoices.firstIndex(where: { abs($0 - value) < 0.0001 }).map { Self.budgetActions[$0] }
            let item = NSMenuItem(title: String(format: "    $%.2f", value) + (action == nil ? "（config.json 里设的）" : ""),
                                  action: action, keyEquivalent: "")
            item.target = self
            item.state = abs(value - settings.dailyBudgetUSD) < 0.0001 ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    @objc private func openSettings(_ sender: Any?) {
        SetupWindowController.shared.show(.settings)
    }

    @objc private func useLuna(_ sender: Any?) { usePreset(0) }
    @objc private func useTerra(_ sender: Any?) { usePreset(1) }
    @objc private func useAuto(_ sender: Any?) { usePreset(2) }
    @objc private func useOpus(_ sender: Any?) { usePreset(3) }

    private func usePreset(_ index: Int) {
        let preset = Engine.presets[index]
        var changes: [String: Any] = ["provider": "openai", "model": preset.model, "effort": preset.effort]
        // Opus 每次约 $0.0013，每日上限 $0.10 打七八十句就停了。选它时上限至少调到 $1（菜单里能看到，也能再改）
        if preset.model.hasPrefix("claude-opus") && Engine.shared.settings.dailyBudgetUSD < 1.0 {
            changes["daily_budget_usd"] = 1.0
        }
        Engine.shared.updateConfig(changes)
    }

    @objc private func useCustom(_ sender: Any?) {
        Engine.shared.updateConfig(["provider": "custom"])
    }

    // $2、$5 是 0.9.21 加的：用 Opus 时一天 $1 不够（用户 2026-12-11）
    static let budgetChoices = [0.10, 0.20, 0.50, 1.00, 2.00, 5.00]
    static let budgetActions = [#selector(setBudget10), #selector(setBudget20), #selector(setBudget50),
                                        #selector(setBudget100), #selector(setBudget200), #selector(setBudget500)]
    @objc private func setBudget10(_ sender: Any?) { setBudget(0.10) }
    @objc private func setBudget20(_ sender: Any?) { setBudget(0.20) }
    @objc private func setBudget50(_ sender: Any?) { setBudget(0.50) }
    @objc private func setBudget100(_ sender: Any?) { setBudget(1.00) }
    @objc private func setBudget200(_ sender: Any?) { setBudget(2.00) }
    @objc private func setBudget500(_ sender: Any?) { setBudget(5.00) }

    private func setBudget(_ value: Double) {
        Engine.shared.updateConfig(["daily_budget_usd": value])
        scheduleAI()  // 刚从「到上限」调高时，正在打的这句也马上请求
    }

    @objc private func toggleLaunchAtLogin(_ sender: Any?) {
        Engine.shared.updateConfig(["launch_at_login": !(Engine.shared.settings.launchAtLogin && LoginItem.isEnabled)])
        LoginItem.sync()
        // 在系统设置里被关掉的登录项，程序不能自己再打开：打开「登录项」设置页让用户自己开
        if Engine.shared.settings.launchAtLogin && !LoginItem.isEnabled { LoginItem.openSettings() }
    }

    @objc private func toggleWindowTitle(_ sender: Any?) {
        let on = !Engine.shared.settings.readWindowTitle
        Engine.shared.updateConfig(["read_window_title": on])
        if on && !WindowTitle.trusted { WindowTitle.requestPermission() }
        if !on { windowTitle = ""; Self.lastTitle = "" }
    }

    @objc private func askWindowTitlePermission(_ sender: Any?) {
        WindowTitle.requestPermission()
    }

    @objc private func toggleAI(_ sender: Any?) {
        Engine.shared.updateConfig(["ai_enabled": !Engine.shared.settings.aiEnabled])
        if !Engine.shared.settings.aiEnabled { cancelAI() }
    }

    // MARK: - 按键

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event, let client = sender as? IMKTextInput else { return false }
        // 密码框（安全输入）和黑名单 App（系统密码窗、钥匙串、密码管理器……）里完全不介入：
        // 按键原样交给 App，不转换、不记历史、不请求模型
        let secure = IsSecureEventInputEnabled()
        if secure || Engine.shared.settings.blockedApps.contains(client.bundleIdentifier() ?? "") {
            if Date().timeIntervalSince(Self.lastSkipLog) > 60 {  // 万一「打不出中文」，查日志能知道是不是这个原因
                Self.lastSkipLog = Date()
                Log.write("skipped: \(secure ? "secure input is on (password field, or an app such as Terminal's Secure Keyboard Entry)" : "blocked app \(client.bundleIdentifier() ?? "")")")
            }
            if state.isComposing { cancelAI(); Rime.shared.clear(ensureSession()); state = Rime.State(); typed = [] ; Self.panel.hide() }
            return false
        }
        let session = ensureSession()

        if event.type == .flagsChanged {
            return handleShift(event, client, session)
        }
        guard event.type == .keyDown else { return false }
        if waitingToCommit { finishWaitingCommit(client) }  // 等模型时又按了键：不等了，先上屏
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.capsLock) && !state.isComposing { return false }  // Caps Lock：直接打英文
        if flags.contains(.command) { return false }                         // Cmd 快捷键交给 App

        // ↑ ↓ 翻页（打字过程中 - = 留给 orders-service 这类名字，不再用来翻页）
        if state.isComposing && (event.keyCode == 125 || event.keyCode == 126) && flags.isDisjoint(with: [.control, .option]) {
            return feed(event.keyCode == 125 ? Rime.Key.pageDown : Rime.Key.pageUp, 0, client, session)
        }
        // ← →：参考搜狗，既能在拼音里移光标，又能选候选（规则见 moveWithArrow）
        if state.isComposing && (event.keyCode == 123 || event.keyCode == 124) && flags.isDisjoint(with: [.control, .option]) {
            moveWithArrow(right: event.keyCode == 124, client, session)
            return true
        }

        // 数字是要打的数字（留在句子里、不交给 Rime）还是选候选，规则见 digitTypesNumber
        if state.isComposing, flags.isDisjoint(with: [.control, .option, .shift]), let ch = event.characters,
           ch.count == 1, let digit = ch.first, digit.isASCII, digit.isNumber {
            let at = typedIndex(forRime: state.caret)
            if Self.digitTypesNumber(digit, previous: at > 0 ? typed[at - 1].ch : nil,
                                     beforePrevious: at > 1 ? typed[at - 2].ch : nil, english: englishValid) {
                editLocally(client) { typed.insert((digit, false), at: at) }
                return true
            }
        }

        // 大模型结果是第 1 个候选时，几个键由我们处理
        if state.isComposing, let handled = handleWithAI(event, flags, client, session) {
            return handled
        }

        // 打字过程中的空格：分隔符，不上屏（英文单词之间要能自然地打空格）
        if state.isComposing && event.keyCode == 49 && flags.isDisjoint(with: [.control, .option]) {
            typedChar = " "
            return feed(Int32(UInt8(ascii: "'")), 0, client, session)
        }

        // 打字过程中的标点：留在这一句里，不交给 Rime（Rime 会把它当成「标点上屏」）
        if state.isComposing, flags.isDisjoint(with: [.control, .option]), let ch = event.characters,
           ch.unicodeScalars.count == 1, let scalar = ch.unicodeScalars.first, Self.isSentencePunctuation(scalar) {
            let at = typedIndex(forRime: state.caret)
            editLocally(client) { typed.insert((Character(scalar), false), at: at) }
            return true
        }
        // 删除键要删的（光标前一个）是只留在我们这边的标点：自己删，不用告诉 Rime
        if state.isComposing && event.keyCode == 51 {
            let before = typedIndex(forRime: state.caret) - 1
            if before >= 0 && before < typed.count && !typed[before].inRime {
                editLocally(client) { typed.remove(at: before) }
                return true
            }
        }

        // 回车：上屏第 1 个候选（没有模型结果时就是 Rime 的首选），Shift+回车上屏原始字母
        if state.isComposing && (event.keyCode == 36 || event.keyCode == 76) {
            if !flags.contains(.shift) && shouldWaitForAI {
                startWaitingCommit(client)
                return true
            }
            if flags.contains(.shift) {
                insert(rawText, client, raw: rawText, conversion: nil)
                Rime.shared.clear(session)
                refresh(client, session)
            } else {
                feed(Rime.Key.space, 0, client, session)
            }
            return true
        }

        guard let (keycode, mask) = rimeKey(event, flags) else { return false }
        if keycode >= 0x20 && keycode < 0x7f, let scalar = UnicodeScalar(UInt32(keycode)) { typedChar = Character(scalar) }
        return feed(keycode, mask, client, session)
    }

    /// 返回 nil 表示不归我们管，交给 Rime
    private func handleWithAI(_ event: NSEvent, _ flags: NSEvent.ModifierFlags,
                              _ client: IMKTextInput, _ session: RimeSessionId) -> Bool? {
        let items = displayed()
        let hasTop = aiValid || englishValid
        // 原样字母候选插在 Rime 的候选中间时，数字键也要按显示的顺序选，不能直接交给 Rime
        let hasRaw = items.contains { if case .raw = $0 { return true } else { return false } }
        guard hasTop || hasRaw else { return nil }
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if isReturn && flags.contains(.shift) { return nil }
        let ch = event.characters ?? ""

        if isReturn && flags.isDisjoint(with: [.shift, .control, .option]) {
            guard hasTop else { return nil }  // 没有模型和英文结果时，回车照常交给后面（Rime 首选、等模型）
            if aiHighlighted {
                commitTop(client, session)
            } else {
                feed(Rime.Key.space, 0, client, session)
            }
            return true
        }
        if ch.count == 1, let digit = Int(ch), digit >= 1, digit <= 9, flags.isDisjoint(with: [.control, .option]) {
            guard digit <= items.count else { return true }
            switch items[digit - 1] {
            case .ai: commitAI(client, session)
            case .aiAlt: commitAIAlt(client, session)
            case .english: commitEnglish(client, session)
            case .raw: commitRaw(client, session)
            case .rime(let index):
                Rime.shared.selectOnPage(session, index)
                afterRime(client, session, rawBefore: state.input)
            }
            return true
        }
        return nil
    }

    /// → ：光标不在末尾就右移一格；在末尾就把高亮移到下一个候选。
    /// ← ：高亮不在第一个候选就左移；已经在第一个就把光标在拼音里左移一格（之后可以删改前面打错的字母）。
    private func moveWithArrow(right: Bool, _ client: IMKTextInput, _ session: RimeSessionId) {
        let hasTop = aiValid || englishValid
        let rimeShown = displayed().contains { if case .rime = $0 { return true } else { return false } }
        if right {
            if state.caret < state.input.count {
                Rime.shared.setCaret(session, state.caret + 1)
                refresh(client, session)
            } else if hasTop && aiHighlighted {
                if rimeShown { aiHighlighted = false; render(client) }
            } else {
                feed(Rime.Key.down, 0, client, session)  // 下一个候选
            }
        } else {
            if hasTop && !aiHighlighted {
                if state.highlighted == 0 { aiHighlighted = true; render(client) } else { feed(Rime.Key.up, 0, client, session) }
            } else if !hasTop && state.highlighted > 0 {
                feed(Rime.Key.up, 0, client, session)    // 上一个候选
            } else if state.caret > 0 {
                Rime.shared.setCaret(session, state.caret - 1)
                refresh(client, session)
            }
        }
    }

    /// 打字过程中按数字键：true 是要打的数字，false 是选候选。
    /// - 紧跟在字母后面：选候选（nihao2 选第 2 个，和搜狗一样）；已经识别成整句英文时是数字
    /// - 紧跟在 , . ? ! ; : 后面：标点前面是数字就还是数字（3.5、10:30、1,000），否则选候选（haode,2、nihao?3）。
    ///   以前一律当数字，用户反馈标点后面没法用数字选词（2026-11-29）
    /// - 紧跟在空格、数字、$ # + ( 这类符号后面：数字（Can you come at 10 am?、$5、#3、+1）
    /// 0 不是选词键，除了字母后面都当数字
    static func digitTypesNumber(_ digit: Character, previous: Character?, beforePrevious: Character?, english: Bool) -> Bool {
        guard let previous else { return false }
        if previous.isLetter { return english }
        if ",.?!;:".contains(previous) { return digit == "0" || (beforePrevious?.isNumber ?? false) }
        return true
    }

    /// 打字过程中会留在句子里的标点：可打印 ASCII 里除了字母、数字、空格和撇号以外的
    static func isSentencePunctuation(_ s: UnicodeScalar) -> Bool {
        s.value > 0x20 && s.value < 0x7f && s != "'" && !CharacterSet.alphanumerics.contains(s)
    }

    /// 给模型、本机英文识别和「abc」候选用的整句：去掉首尾空格，连续的空格合成一个
    private var aiSentence: String { Self.normalizedSentence(rawText) }

    static func normalizedSentence(_ s: String) -> String {
        s.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    }

    /// 你实际打的整句（带空格、撇号、标点）
    private var rawText: String {
        guard typed.filter(\.inRime).count == state.input.count else {
            return state.input.replacingOccurrences(of: "'", with: " ")  // 对不上时退回只看 Rime 的输入
        }
        return String(typed.map(\.ch))
    }

    private var rimeCount: Int { typed.filter(\.inRime).count }

    /// typed 里第 p 个「Rime 看得到的字符」的位置（p 等于总数时是末尾）。只在我们这边的标点不算
    private func typedIndex(forRime p: Int) -> Int {
        var count = 0
        for (i, t) in typed.enumerated() where t.inRime {
            if count == p { return i }
            count += 1
        }
        return typed.count
    }

    /// Rime 的输入变了之后同步 typed。光标可能在中间，所以比较前后两次的输入：
    /// 找出中间被删掉 / 插进来的那段，在 typed 的对应位置照做；对不上就按 Rime 重建（标点会丢）
    private func syncTyped(oldInput: String) {
        defer { typedChar = nil }
        let old = Array(oldInput), new = Array(state.input)
        if new.isEmpty { typed = []; return }
        if new == old { return }
        guard rimeCount == old.count else { typed = new.map { ($0 == "'" ? " " : $0, true) }; return }
        var p = 0
        while p < min(old.count, new.count) && old[p] == new[p] { p += 1 }
        var s = 0
        while s < min(old.count, new.count) - p && old[old.count - 1 - s] == new[new.count - 1 - s] { s += 1 }
        let removed = old.count - p - s, added = Array(new[p..<(new.count - s)])
        let at = typedIndex(forRime: p)
        for _ in 0..<removed {  // 删掉 Rime 删掉的那几个字符（中间夹着的标点留着）
            if let i = typed[at...].firstIndex(where: { $0.inRime }) { typed.remove(at: i) }
        }
        let inserted: [(ch: Character, inRime: Bool)] = added.map { c in
            (added.count == 1 && typedChar != nil ? typedChar! : (c == "'" ? " " : c), true)
        }
        typed.insert(contentsOf: inserted, at: min(at, typed.count))
    }

    /// 只改我们这边（标点）的编辑：改完重新判断英文、重新等停顿、重画
    private func editLocally(_ client: IMKTextInput, _ edit: () -> Void) {
        let oldKey = currentKey
        edit()
        contextChanged(from: oldKey)
        render(client)
    }

    /// 句末只在我们这边的标点（Rime 不知道），Rime 自己上屏时接在后面；中文结果配全角标点
    private func trailingPunctuation(for committed: String) -> String {
        let tail = String(typed.reversed().prefix(while: { !$0.inRime }).reversed().map(\.ch))
        guard committed.unicodeScalars.contains(where: { $0.value >= 0x3400 && $0.value <= 0x9FFF }) else { return tail }
        let fullWidth: [Character: Character] = [",": "，", ".": "。", "?": "？", "!": "！", ";": "；", ":": "：", "(": "（", ")": "）"]
        return String(tail.map { fullWidth[$0] ?? $0 })
    }

    private var englishValid: Bool { english != nil && state.pageNo == 0 && state.selStart == 0 }

    /// 模型结果对当前这一句还有效：字母和选定位置都没变、在第一页
    private var aiValid: Bool {
        guard let ai else { return false }
        return ai.key == currentKey && state.pageNo == 0
    }

    // MARK: - 回车等模型（只在句子里有空格、也就是中英混打时）

    /// 句子里有用户打的空格时，Rime 的首选基本是乱的（「you can try」会变成「有餐厅人员」），回车先等模型
    private var shouldWaitForAI: Bool {
        Engine.shared.settings.aiEnabled && Engine.shared.keyAvailable && Engine.shared.settings.commitWaitMs > 0
            && (aiSentence.contains(" ") || aiSentence.contains("'")) && !aiValid && !englishValid
            && !Engine.shared.overBudgetToday()
    }

    private func startWaitingCommit(_ client: IMKTextInput) {
        waitingToCommit = true
        debounce?.invalidate()
        if inFlightKey != currentKey { requestAI() }  // 还没发就马上发，不等停顿
        render(client)
        commitDeadline?.invalidate()
        let wait = Double(Engine.shared.settings.commitWaitMs) / 1000
        commitDeadline = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            guard let self, self.waitingToCommit, let client = self.client() else { return }
            Log.write("commit wait timeout, used rime")
            self.finishWaitingCommit(client)
        }
    }

    /// 模型结果到了就上屏模型的，否则上屏 Rime 的首选
    private func finishWaitingCommit(_ client: IMKTextInput) {
        waitingToCommit = false
        commitDeadline?.invalidate()
        if aiValid || englishValid {
            commitTop(client, session)
        } else {
            feed(Rime.Key.space, 0, client, session)
        }
    }

    /// Shift 单独按下再松开：交给 Rime 切换中英文（雾凇拼音的默认行为）
    private func handleShift(_ event: NSEvent, _ client: IMKTextInput, _ session: RimeSessionId) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        defer { lastFlags = flags }
        // 默认不用 Shift 切中英：中英混打靠本机英文识别和 AI 候选；纯英文可以用 Caps Lock
        guard Engine.shared.settings.shiftTogglesAscii else { return false }
        let key: Int32
        switch event.keyCode {
        case 56: key = Rime.Key.shiftL
        case 60: key = Rime.Key.shiftR
        default: return false
        }
        let pressed = flags.contains(.shift) && !lastFlags.contains(.shift)
        let released = !flags.contains(.shift) && lastFlags.contains(.shift)
        guard pressed || released else { return false }
        return feed(key, released ? Rime.Mask.release : 0, client, session)
    }

    /// macOS 按键 → Rime 键值
    private func rimeKey(_ event: NSEvent, _ flags: NSEvent.ModifierFlags) -> (Int32, Int32)? {
        var mask: Int32 = 0
        if flags.contains(.shift) { mask |= Rime.Mask.shift }
        if flags.contains(.control) { mask |= Rime.Mask.control }
        if flags.contains(.option) { mask |= Rime.Mask.alt }
        switch event.keyCode {
        case 36, 76: return (Rime.Key.returnKey, mask)
        case 48: return (Rime.Key.tab, mask)
        case 51: return (Rime.Key.backSpace, mask)
        case 53: return (Rime.Key.escape, mask)
        case 117: return (Rime.Key.delete, mask)
        case 115: return (Rime.Key.home, mask)
        case 119: return (Rime.Key.end, mask)
        case 116: return (Rime.Key.pageUp, mask)
        case 121: return (Rime.Key.pageDown, mask)
        // 候选条是横的：← → 在候选之间移动（交给 Rime 的「上一个 / 下一个候选」），不在拼音里移光标
        case 123: return (Rime.Key.up, mask)
        case 124: return (Rime.Key.down, mask)
        case 125: return (Rime.Key.down, mask)
        case 126: return (Rime.Key.up, mask)
        default: break
        }
        // 可打印字符：用实际打出来的字符（Shift+1 就是 !），Ctrl/Option 组合用不带修饰的字符
        let chars = flags.contains(.control) || flags.contains(.option)
            ? event.charactersIgnoringModifiers : event.characters
        guard let scalar = chars?.unicodeScalars.first, chars?.unicodeScalars.count == 1,
              scalar.value >= 0x20, scalar.value < 0x7f else { return nil }
        return (Int32(scalar.value), mask)
    }

    // MARK: - 和 Rime 来回

    @discardableResult
    private func feed(_ keycode: Int32, _ mask: Int32, _ client: IMKTextInput, _ session: RimeSessionId) -> Bool {
        let wasComposing = state.isComposing
        let rawBefore = state.input
        if !wasComposing { startSentence(client) }
        let handled = Rime.shared.processKey(session, keycode, mask)
        afterRime(client, session, rawBefore: rawBefore)
        return handled
    }

    private func afterRime(_ client: IMKTextInput, _ session: RimeSessionId, rawBefore: String) {
        if let text = Rime.shared.takeCommit(session) {
            // 整句都上屏了的话，把只留在我们这边的句末标点接上
            let suffix = Rime.shared.state(session).isComposing ? "" : trailingPunctuation(for: text)
            insert(text + suffix, client, raw: rawBefore, conversion: nil)
        }
        refresh(client, session)
    }

    private func refresh(_ client: IMKTextInput, _ session: RimeSessionId) {
        let oldKey = currentKey
        let oldInput = state.input
        state = Rime.shared.state(session)
        syncTyped(oldInput: oldInput)
        contextChanged(from: oldKey)
        render(client)
    }

    /// 整句（字母、标点、选定位置）变了：旧的模型结果作废，重新判断英文，重新等停顿
    private func contextChanged(from oldKey: String) {
        guard currentKey != oldKey || !state.isComposing else { return }
        ai = nil
        aiHighlighted = true
        // 有空格（多个词）、没选过词时，看看是不是一整句英文
        english = state.selStart == 0 && aiSentence.contains(" ") && English.isSentence(aiSentence) ? aiSentence : nil
        // 这句话不久前请求过（加了空格又删掉之类）：直接用上次的结果，不用等停顿、不再请求
        if state.isComposing, let hit = cachedAI() {
            debounce?.invalidate()
            ai = hit
            Log.write("ai cache hit")  // 不记内容
            return
        }
        scheduleAI()
    }

    private func startSentence(_ client: IMKTextInput) {
        let bundleID = client.bundleIdentifier() ?? ""
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        appName = running?.localizedName ?? bundleID
        readWindowTitle(pid: running?.processIdentifier)
        beforeCursor = ""
        let selection = client.selectedRange()
        if selection.location != NSNotFound && selection.location > 0 {
            let start = max(0, selection.location - Engine.shared.settings.contextBeforeChars)
            let text: NSAttributedString? = client.attributedSubstring(
                from: NSRange(location: start, length: selection.location - start))
            beforeCursor = text?.string ?? ""
        }
        afterCursor = ""
        let length = client.length()
        if selection.location != NSNotFound {
            let start = selection.location + selection.length
            if start < length && Engine.shared.settings.contextAfterChars > 0 {
                let text: NSAttributedString? = client.attributedSubstring(
                    from: NSRange(location: start, length: min(Engine.shared.settings.contextAfterChars, length - start)))
                afterCursor = text?.string ?? ""
            }
        }
    }

    /// 在后台读窗口标题（辅助功能接口会阻塞，最多约 0.2 秒），不卡打字。停顿 0.5 秒后才请求模型，那时早就读好了
    private func readWindowTitle(pid: pid_t?) {
        windowTitle = ""
        titleGeneration += 1
        guard Engine.shared.settings.readWindowTitle, let pid else { return }
        let generation = titleGeneration
        let app = appName
        DispatchQueue.global(qos: .userInitiated).async {
            let trusted = WindowTitle.trusted
            var title = trusted ? WindowTitle.read(pid: pid) ?? "" : ""
            if title == app { title = "" }  // 标题就是 App 名时没有额外信息
            DispatchQueue.main.async { [weak self] in
                if Self.lastTitleTrusted != trusted {
                    Self.lastTitleTrusted = trusted
                    Log.write(trusted ? "window title: accessibility allowed" : "window title: accessibility not allowed (menu → 读取窗口标题)")
                }
                if trusted { Self.lastTitle = title }
                guard let self, self.titleGeneration == generation else { return }
                self.windowTitle = title
            }
        }
    }

    private func insert(_ text: String, _ client: IMKTextInput, raw: String, conversion: Conversion?) {
        guard !text.isEmpty else { return }
        client.insertText(text, replacementRange: noReplacement)
        guard !raw.isEmpty else { return }  // 没在打字时单独打的标点之类，不记进历史
        let model = conversion?.model ?? "rime"
        Store.shared.add(app: appName, window: windowTitle, raw: raw, text: text, fixes: conversion?.fixes ?? [], model: model)
    }

    private func commitAI(_ client: IMKTextInput, _ session: RimeSessionId) {
        guard let ai else { return }
        insert(ai.full, client, raw: rawText, conversion: ai.conversion)
        Rime.shared.clear(session)
        refresh(client, session)
    }

    private func commitAIAlt(_ client: IMKTextInput, _ session: RimeSessionId) {
        guard let ai, !ai.altFull.isEmpty else { return }
        insert(ai.altFull, client, raw: rawText, conversion: ai.conversion)
        Rime.shared.clear(session)
        refresh(client, session)
    }

    private func commitEnglish(_ client: IMKTextInput, _ session: RimeSessionId) {
        guard let english else { return }
        insert(english, client, raw: rawText, conversion: nil)
        Rime.shared.clear(session)
        refresh(client, session)
    }

    /// 上屏你打的原样字母（英文单词、名字），和 Shift+回车一样
    private func commitRaw(_ client: IMKTextInput, _ session: RimeSessionId) {
        insert(rawCandidate ?? aiSentence, client, raw: rawText, conversion: nil)
        Rime.shared.clear(session)
        refresh(client, session)
    }

    /// 上屏第 1 个候选：模型结果优先，其次本机识别出的英文原文
    private func commitTop(_ client: IMKTextInput, _ session: RimeSessionId) {
        if aiValid { commitAI(client, session) } else if englishValid { commitEnglish(client, session) }
    }

    private func commitBest(_ client: IMKTextInput) {
        guard session != 0, state.isComposing else { return }
        if (aiValid || englishValid) && aiHighlighted {
            commitTop(client, session)
        } else {
            // 交给 Rime 按它的规则上屏（选定的部分 + 当前首选）
            let raw = rawText
            Rime.shared.commitComposition(session)
            if let text = Rime.shared.takeCommit(session) {
                insert(text + trailingPunctuation(for: text), client, raw: raw, conversion: nil)
            }
            Rime.shared.clear(session)
            refresh(client, session)
        }
    }

    // MARK: - 大模型

    private func scheduleAI() {
        debounce?.invalidate()
        guard Engine.shared.settings.aiEnabled, Engine.shared.keyAvailable, state.isComposing,
              !Rime.shared.isAsciiMode(session), !Engine.shared.overBudgetToday() else {
            cancelAI()
            return
        }
        let delay = Double(Engine.shared.settings.debounceMs) / 1000
        debounce = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            self?.requestAI()
        }
    }

    private func cancelAI() {
        debounce?.invalidate()
        requestTask?.cancel()
        requestTask = nil
        inFlightKey = nil
        ai = nil
    }

    /// 缓存的键：整句 + 已选开头 + App、窗口标题、光标前后文字 + 模型设置（和发给模型的上下文对应）
    private func aiCacheKey() -> String {
        let ep = Engine.shared.settings.endpoint
        return AICache.key(sentence: currentKey, confirmed: state.selStart > 0 ? state.confirmed : "",
                           app: appName, window: windowTitle, before: beforeCursor, after: afterCursor,
                           model: "\(ep.baseURL)|\(ep.model)|\(ep.effort ?? "")")
    }

    private func cachedAI() -> AIResult? {
        guard Engine.shared.settings.aiEnabled, !Rime.shared.isAsciiMode(session),
              let conversion = Self.aiCache.get(aiCacheKey()) else { return nil }
        return Self.aiResult(key: currentKey, prefix: state.selStart > 0 ? state.confirmed : "", conversion: conversion)
    }

    /// 模型结果 → 候选条用的形式。没保留已选的开头、或者去掉开头后什么都不剩，就不能用
    private static func aiResult(key: String, prefix: String, conversion: Conversion) -> AIResult? {
        guard !conversion.text.isEmpty, conversion.text.hasPrefix(prefix) else { return nil }
        let shown = String(conversion.text.dropFirst(prefix.count))
        guard !shown.isEmpty else { return nil }
        // 第二种理解也必须保留已选的开头，和第一种一样就不要
        let alt = conversion.alt
        let altOK = !alt.isEmpty && alt != conversion.text && alt.hasPrefix(prefix)
        return (key, conversion.text, shown, altOK ? alt : "", altOK ? String(alt.dropFirst(prefix.count)) : "", conversion)
    }

    private func requestAI() {
        let key = currentKey
        let cacheKey = aiCacheKey()
        // 始终给整句原始字母；选过一部分词时，再告诉模型「开头已经选好了」，它的输出必须以此开头
        let prefix = state.selStart > 0 ? state.confirmed : ""
        let raw = aiSentence
        guard !raw.isEmpty, ai?.key != key, inFlightKey != key else { return }
        requestTask?.cancel()  // 过时的请求不要了
        inFlightKey = key
        if let client = client() { render(client) }  // 显示「AI…」
        // Rime 的整句首选（第一页第一个候选；选过词时接在已选的开头后面）。发不发给模型由 Engine 按模型决定
        let top = state.pageNo == 0 ? state.candidates.first?.text ?? "" : ""
        let ctx = InputContext(app: appName, history: Store.shared.recent(app: appName),
                               beforeCursor: beforeCursor, confirmed: prefix, afterCursor: afterCursor, window: windowTitle,
                               rimeTop: top.isEmpty ? "" : prefix + top)
        requestTask = Task { @MainActor [weak self] in
            do {
                let conversion = try await Engine.shared.convert(raw: raw, ctx: ctx)
                self?.aiFinished(key: key, cacheKey: cacheKey, prefix: prefix, conversion: conversion)
            } catch is CancellationError {
            } catch let error as URLError where error.code == .cancelled {
            } catch {
                Log.write("error \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
                self?.aiFinished(key: key, cacheKey: cacheKey, prefix: prefix, conversion: nil)
            }
        }
    }

    private func aiFinished(key: String, cacheKey: String, prefix: String, conversion: Conversion?) {
        if inFlightKey == key { inFlightKey = nil }
        let result = conversion.flatMap { Self.aiResult(key: key, prefix: prefix, conversion: $0) }
        if let conversion, !conversion.text.isEmpty, !conversion.text.hasPrefix(prefix) {
            Log.write("ai output ignored: does not keep the confirmed prefix")  // 不记内容
        }
        // 能用的结果都存进缓存，按请求时的键：请求在路上时加了空格，结果回来也留着，删掉空格就能用
        if let conversion, result != nil { Self.aiCache.put(cacheKey, conversion) }
        guard key == currentKey, let client = client() else { return }  // 已经过时
        if let result {
            ai = result
            aiHighlighted = true
        }
        if waitingToCommit { finishWaitingCommit(client) } else { render(client) }
    }

    // MARK: - 显示

    /// 原样字母候选：还没选过词、在第一页、不太长（整句混打交给模型）时才给
    private var rawCandidate: String? {
        guard state.selStart == 0, state.pageNo == 0 else { return nil }
        return CandidateOrder.rawCandidate(aiSentence)
    }

    /// 候选条上实际显示的顺序（规则见 CandidateOrder.slots）
    private func displayed() -> [Slot] {
        let raw = rawCandidate
        return CandidateOrder.slots(ai: aiValid ? ai?.shown : nil, english: englishValid ? english : nil,
                                    alt: aiValid ? ai?.altShown : nil, rime: state.candidates.map(\.text),
                                    raw: raw, learned: raw.map { Store.shared.typedLiterally($0) } ?? false)
    }

    private func render(_ client: IMKTextInput) {
        guard state.isComposing else {
            client.setMarkedText("", selectionRange: NSRange(location: 0, length: 0), replacementRange: noReplacement)
            Self.panel.hide()
            return
        }
        // 输入框里显示你实际打的字母（带你打的空格），不显示 Rime 把字母当拼音切开的结果，
        // 不然英文会变成「ho w a b ou t」；选过词时显示「已选的字 + 剩下的字母」
        let inline = state.selStart > 0 ? state.confirmed + state.pending : rawText
        let marked = NSAttributedString(string: inline, attributes: [
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .markedClauseSegment: 0,
        ])
        // 光标跟着 Rime 的光标走（← 移进拼音里时能看到位置）；选过词时放在末尾
        let caret = state.selStart > 0 || rimeCount != state.input.count ? inline.utf16.count
            : String(typed[0..<typedIndex(forRime: state.caret)].map(\.ch)).utf16.count
        client.setMarkedText(marked, selectionRange: NSRange(location: caret, length: 0),
                             replacementRange: noReplacement)

        let slots = displayed()
        let hasTop = slots.first.map { if case .rime = $0 { return false } else { return true } } ?? false
        let hasAI = slots.first.map { if case .ai = $0 { return true } else { return false } } ?? false
        let items: [CandidateItem] = slots.enumerated().map { n, slot in
            switch slot {
            case .ai:
                return CandidateItem(label: "\(n + 1)", text: ai!.shown, comment: "", badge: "AI",
                                     highlighted: n == 0 && aiHighlighted)
            case .english:
                return CandidateItem(label: "\(n + 1)", text: english!, comment: "", badge: "EN",
                                     highlighted: n == 0 && aiHighlighted)
            case .aiAlt:
                return CandidateItem(label: "\(n + 1)", text: ai!.altShown, comment: "", badge: "AI",
                                     highlighted: n == 0 && aiHighlighted)
            case .raw:
                return CandidateItem(label: "\(n + 1)", text: rawCandidate ?? aiSentence, comment: "", badge: "abc",
                                     highlighted: false)
            case .rime(let i):
                let c = state.candidates[i]
                let highlighted = hasTop ? (!aiHighlighted && i == state.highlighted) : i == state.highlighted
                return CandidateItem(label: "\(n + 1)", text: c.text, comment: c.comment, badge: nil,
                                     highlighted: highlighted)
            }
        }
        var rect = NSRect.zero
        _ = client.attributes(forCharacterIndex: 0, lineHeightRectangle: &rect)
        let tail: String? = inFlightKey == currentKey && !hasAI ? "AI…"
            : (Engine.shared.settings.aiEnabled && !Engine.shared.keyAvailable ? "AI：在菜单里设置 key" : nil)
        Self.panel.show(items: items, tail: tail,
                        hasPrev: state.pageNo > 0, hasNext: !state.isLastPage, near: rect)
    }
}
