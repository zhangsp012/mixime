import Foundation
import SQLite3

/// ~/.mixime 下的本地数据：输入历史（和 Python 原型共用同一个 history.db）、词表、日志。
/// 全部只存在本机。
enum Paths {
    // 测试时可以用环境变量 MIXIME_HOME 指到一个空目录，模拟新机器第一次使用
    static let dir = getenv("MIXIME_HOME").map { URL(fileURLWithPath: String(cString: $0)) }
        ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".mixime")
    static let history = dir.appendingPathComponent("history.db")
    static let terms = dir.appendingPathComponent("terms")
    static let config = dir.appendingPathComponent("config.json")
    static let termFilter = dir.appendingPathComponent("term_filter.json")  // 模型对历史高频词的判断（TermFilter）
    static let log = dir.appendingPathComponent("ime.log")
}

/// 只记时间、耗时和错误，不记你打的内容。
enum Log {
    private static let queue = DispatchQueue(label: "mixime.log")
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func write(_ message: String) {
        let line = "\(formatter.string(from: Date())) \(message)\n"
        queue.async {
            try? FileManager.default.createDirectory(at: Paths.dir, withIntermediateDirectories: true)
            if let handle = try? FileHandle(forWritingTo: Paths.log) {
                handle.seekToEndOfFile()
                handle.write(line.data(using: .utf8)!)
                try? handle.close()
            } else {
                try? line.data(using: .utf8)!.write(to: Paths.log)
            }
        }
    }

    /// 等排队的日志都写完（_exit 之前调用，不然最后几行会丢）
    static func flush() { queue.sync {} }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// 本地输入历史，表结构和 prototype/history.py 一样。
final class Store {
    static let shared = Store()
    private var db: OpaquePointer?
    private let lock = NSLock()

    private init() {
        try? FileManager.default.createDirectory(at: Paths.dir, withIntermediateDirectories: true)
        let path = Paths.history.path
        let isNew = !FileManager.default.fileExists(atPath: path)
        guard sqlite3_open(path, &db) == SQLITE_OK else {
            Log.write("history: open failed")
            db = nil
            return
        }
        if isNew { chmod(path, 0o600) }  // 只有自己能读
        exec("""
            CREATE TABLE IF NOT EXISTS entries (
                id INTEGER PRIMARY KEY,
                ts REAL NOT NULL,
                app TEXT NOT NULL DEFAULT '',
                window TEXT NOT NULL DEFAULT '',
                raw TEXT NOT NULL,
                text TEXT NOT NULL,
                fixes TEXT NOT NULL DEFAULT '[]',
                model TEXT NOT NULL DEFAULT ''
            )
            """)
        exec("CREATE INDEX IF NOT EXISTS entries_app_ts ON entries (app, ts)")
        // 每次模型请求的用量和估算费用，用来在菜单里显示花了多少、控制每日上限
        exec("""
            CREATE TABLE IF NOT EXISTS usage (
                ts REAL NOT NULL,
                model TEXT NOT NULL,
                input INTEGER NOT NULL,
                cached INTEGER NOT NULL,
                output INTEGER NOT NULL,
                cost REAL NOT NULL
            )
            """)
        exec("CREATE INDEX IF NOT EXISTS usage_ts ON usage (ts)")
        loadLiteral()
    }

    // MARK: 按原样上屏过的字母串（「abc」候选排第 2 用）

    /// 最近一次是按原样上屏的字母串（小写）。只在内存里，不写硬盘、不发给模型、不记日志
    private var literal = Set<String>()

    /// 上屏的就是打的字母（大小写可以不同；Rime 上屏时可能接上了只留在输入法这边的句末标点）
    static func isLiteral(raw: String, text: String) -> Bool {
        let r = literalKey(raw), t = text.lowercased()
        guard !r.isEmpty, t.hasPrefix(r) else { return false }
        return t.dropFirst(r.count).allSatisfy { $0.isPunctuation || $0.isSymbol }
    }

    /// 启动时按时间顺序扫一遍历史：最近一次原样上屏的留下，之后选了中文的去掉
    private func loadLiteral() {
        guard let db else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT raw, text FROM entries ORDER BY ts", -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let r = sqlite3_column_text(stmt, 0), let t = sqlite3_column_text(stmt, 1) else { continue }
            let raw = String(cString: r)
            guard raw.count <= 30 else { continue }  // 原样字母候选只给 30 个字符以内的
            updateLiteral(raw: raw, text: String(cString: t))
        }
    }

    /// 小写，去掉首尾空格、连续空格算一个（句尾多打的空格不影响）
    private static func literalKey(_ raw: String) -> String {
        raw.lowercased().split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    }

    private func updateLiteral(raw: String, text: String) {
        let key = Self.literalKey(raw)
        if Self.isLiteral(raw: raw, text: text) { literal.insert(key) } else { literal.remove(key) }
    }

    /// 这串字母最近一次是不是按原样上屏的（不分大小写）
    func typedLiterally(_ raw: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return literal.contains(Self.literalKey(raw))
    }

    func addUsage(model: String, input: Int, cached: Int, output: Int, cost: Double) {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return }
        var stmt: OpaquePointer?
        let sql = "INSERT INTO usage (ts, model, input, cached, output, cost) VALUES (?, ?, ?, ?, ?, ?)"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
        sqlite3_bind_text(stmt, 2, model, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 3, Int64(input))
        sqlite3_bind_int64(stmt, 4, Int64(cached))
        sqlite3_bind_int64(stmt, 5, Int64(output))
        sqlite3_bind_double(stmt, 6, cost)
        sqlite3_step(stmt)
    }

    /// 某个时间点以来的请求次数和估算费用（美元）
    func usage(since: Date) -> (requests: Int, cost: Double) {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return (0, 0) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*), COALESCE(SUM(cost), 0) FROM usage WHERE ts >= ?",
                                 -1, &stmt, nil) == SQLITE_OK else { return (0, 0) }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, since.timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return (0, 0) }
        return (Int(sqlite3_column_int64(stmt, 0)), sqlite3_column_double(stmt, 1))
    }

    private func exec(_ sql: String) {
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    func add(app: String, window: String = "", raw: String, text: String, fixes: [Fix], model: String) {
        lock.lock(); defer { lock.unlock() }
        if raw.count <= 30 { updateLiteral(raw: raw, text: text) }
        guard let db else { return }
        let fixesJSON = (try? JSONSerialization.data(withJSONObject: fixes.map { ["from": $0.from, "to": $0.to] }))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        var stmt: OpaquePointer?
        let sql = "INSERT INTO entries (ts, app, window, raw, text, fixes, model) VALUES (?, ?, ?, ?, ?, ?, ?)"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
        sqlite3_bind_text(stmt, 2, app, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, window, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, raw, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 5, text, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 6, fixesJSON, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 7, model, -1, SQLITE_TRANSIENT)
        sqlite3_step(stmt)
    }

    /// 同一个 App 里最近一小时的输入，按时间顺序，超长时丢掉最旧的。对应 History.recent。
    func recent(app: String, minutes: Double = 60, limit: Int = 12, maxChars: Int = 800) -> String {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return "" }
        var stmt: OpaquePointer?
        let sql = "SELECT text FROM entries WHERE app = ? AND ts >= ? ORDER BY ts DESC LIMIT ?"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return "" }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, app, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970 - minutes * 60)
        sqlite3_bind_int(stmt, 3, Int32(limit))
        var lines: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) { lines.append(String(cString: c)) }
        }
        lines.reverse()
        while !lines.isEmpty && lines.reduce(0, { $0 + $1.count + 1 }) > maxChars { lines.removeFirst() }
        return lines.joined(separator: "\n")
    }

    /// 历史里反复出现的英文词和标识符（产品名、人名、服务名），放进提示词的词表。对应原型的 History.frequent_terms，
    /// 但这里还去掉常用英文词、合并大小写（原型没改）。次数和个数由 config.json 的
    /// frequent_terms_min_count / frequent_terms_max 控制
    func frequentTerms(minCount: Int, limit: Int) -> [String] {
        guard limit > 0 else { return [] }
        lock.lock(); defer { lock.unlock() }
        guard let db else { return [] }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT text FROM entries", -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var counter = TermCounter()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) { counter.add(String(cString: c)) }
        }
        return counter.top(minCount: minCount, limit: limit)
    }

    /// ~/.mixime/terms/*.txt（install.sh 从 prototype/terms 复制过来）+ 历史高频词。fromHistory 是其中来自历史的个数。
    /// 给了 filter 时多取一些候选（frequentMax 的 3 倍、至少 200 个），去掉模型判过不留的，再取前 frequentMax 个；
    /// candidates 是这批候选，交给 TermFilter 去判还没判过的
    func terms(frequentMinCount: Int, frequentMax: Int,
               filter: TermFilter? = nil) -> (terms: [String], fromHistory: Int, candidates: [String]) {
        var seen = Set<String>()
        var out: [String] = []
        let files = (try? FileManager.default.contentsOfDirectory(at: Paths.terms, includingPropertiesForKeys: nil)) ?? []
        for file in files.filter({ $0.pathExtension == "txt" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let content = try? String(contentsOf: file, encoding: .utf8) else { continue }
            for line in content.components(separatedBy: .newlines) {
                let t = line.trimmingCharacters(in: .whitespaces)
                if !t.isEmpty && !t.hasPrefix("#") && seen.insert(t).inserted { out.append(t) }
            }
        }
        let fromFiles = out.count
        let pool = frequentTerms(minCount: frequentMinCount, limit: filter == nil || frequentMax == 0 ? frequentMax : max(frequentMax * 3, 200))
        let picked = frequentMax > 0 ? (filter?.apply(pool) ?? pool).prefix(frequentMax) : []
        for t in picked where seen.insert(t).inserted { out.append(t) }
        return (out, out.count - fromFiles, frequentMax > 0 ? pool : [])
    }
}

/// 统计历史里的英文词：大小写合并后计数（Figma / figma 算一个），跳过常用英文词和 3 个字母以下的
struct TermCounter {
    private var total: [String: Int] = [:]            // 小写 → 次数
    private var forms: [String: [String: Int]] = [:]  // 小写 → 每种写法的次数
    private var firstSeen: [String: Int] = [:]        // 次数一样时先出现的排前面

    mutating func add(_ text: String) {
        for tok in Text.matches(Text.tokenRegex, in: text) where tok.count >= 3 {
            let key = tok.lowercased()
            if Self.commonEnglish.contains(key) { continue }
            if firstSeen[key] == nil { firstSeen[key] = firstSeen.count }
            total[key, default: 0] += 1
            forms[key, default: [:]][tok, default: 0] += 1
        }
    }

    /// 至少出现 minCount 次的，按次数从多到少取前 limit 个。每个词用它最常见的写法；一样多时取带大写字母的
    /// （多半是专有名词的正确写法）
    func top(minCount: Int, limit: Int) -> [String] {
        let keys = total.keys.filter { total[$0]! >= minCount }
            .sorted { (total[$0]!, -firstSeen[$0]!) > (total[$1]!, -firstSeen[$1]!) }
        return keys.prefix(max(0, limit)).map { key in
            forms[key]!.max { a, b in
                (a.value, a.key == a.key.lowercased() ? 0 : 1, a.key) < (b.value, b.key == b.key.lowercased() ? 0 : 1, b.key)
            }!.key
        }
    }

    /// 不进词表的常用英文词（小写，3 个字母以上；更短的本来就不统计）。这些词模型本来就认识，列进提示词只占位置；
    /// you、can、she、men 这类同时也是拼音的，列出来还可能让模型把拼音打成英文。收的是虚词、代词、助动词、
    /// 常用动词和副词，以及缩写被切开后的前半截（don't → don）。这张表里不放名词，名词都留在词表里：产品名、人名正是要让模型知道的，
    /// 而且产品名常常就是普通名词（Slack、Zoom、Notion）。只去掉最泛的几个（thing、time、way…）
    static let commonEnglish: Set<String> = [
        // 冠词、连词、介词
        "the", "and", "but", "nor", "for", "yet", "via", "per", "with", "without", "within", "from", "into", "onto",
        "upon", "about", "above", "below", "after", "before", "again", "against", "among", "around", "between",
        "during", "through", "under", "until", "over", "off", "out", "than", "then", "because", "since", "unless",
        "although", "though", "while", "whether", "either", "neither", "however", "therefore", "also", "too",
        // 代词、限定词
        "you", "your", "yours", "yourself", "she", "her", "hers", "herself", "him", "his", "himself", "its", "itself",
        "our", "ours", "ourselves", "they", "them", "their", "theirs", "themselves", "mine", "myself", "this", "that",
        "these", "those", "who", "whom", "whose", "what", "which", "when", "where", "why", "how", "all", "any", "both",
        "each", "every", "few", "many", "more", "most", "much", "some", "such", "other", "another", "same", "own",
        "one", "two", "three", "first", "last", "next", "something", "anything", "nothing", "everything", "someone",
        "anyone", "everyone", "nobody", "somebody", "everybody",
        // 助动词、be / have / do
        "are", "was", "were", "been", "being", "have", "has", "had", "having", "does", "did", "doing", "done",
        "can", "could", "will", "would", "shall", "should", "may", "might", "must", "need", "ought",
        // 缩写被切开后的前半截
        "don", "doesn", "didn", "isn", "aren", "wasn", "weren", "won", "wouldn", "couldn", "shouldn", "haven",
        "hasn", "hadn", "mustn", "needn", "let",
        // 常用动词
        "get", "got", "gets", "getting", "make", "made", "makes", "making", "take", "took", "taken", "takes", "give",
        "gave", "given", "gives", "come", "came", "comes", "coming", "goes", "going", "gone", "went", "say", "said",
        "says", "see", "saw", "seen", "know", "knew", "known", "think", "thought", "want", "wanted", "like", "liked",
        "look", "looks", "looking", "use", "used", "uses", "using", "find", "found", "tell", "told", "ask", "asked",
        "try", "tried", "trying", "feel", "felt", "keep", "kept", "put", "mean", "means", "meant", "seem", "seems",
        "help", "show", "shown", "call", "called", "work", "works", "working", "start", "started", "stop", "run",
        "running", "set", "add", "added", "read", "write", "wrote", "written", "open", "close", "check", "change",
        "changed", "leave", "left", "turn", "move", "play", "hear", "heard", "send", "sent", "wait", "thank", "thanks",
        "please", "sorry", "hope",
        // 常用形容词、副词
        "not", "now", "yes", "very", "just", "only", "even", "ever", "never", "always", "often", "sometimes",
        "usually", "already", "still", "here", "there", "well", "really", "actually", "probably", "maybe", "perhaps",
        "quite", "rather", "enough", "almost", "else", "away", "back", "down", "far", "soon", "today", "tomorrow",
        "yesterday", "good", "great", "better", "best", "bad", "worse", "worst", "new", "old", "big", "small",
        "little", "long", "high", "low", "right", "wrong", "sure", "able", "different", "important", "real", "true",
        "false", "full", "easy", "hard", "fine", "nice", "okay", "hello", "hey",
        // 常用名词里最泛的几个
        "thing", "things", "time", "times", "way", "ways", "day", "days", "people", "lot", "lots", "kind", "part",
    ]
}

/// 和 prototype/engine.py 里同名逻辑保持一致的文字处理。
enum Text {
    static let tokenRegex = try! NSRegularExpression(pattern: "[A-Za-z][A-Za-z0-9]*(?:[._\\-][A-Za-z0-9]+)*")
    static let nameRegex = try! NSRegularExpression(
        pattern: "[A-Za-z][A-Za-z0-9]*(?:[._\\-][A-Za-z0-9]+)+|[a-z][a-z0-9]*[A-Z][A-Za-z0-9]*")
    private static let cjk = "[\\x{3400}-\\x{4DBF}\\x{4E00}-\\x{9FFF}\\x{F900}-\\x{FAFF}]"
    private static let cjkThenAlnum = try! NSRegularExpression(pattern: "(\(cjk))([A-Za-z0-9])")
    private static let alnumThenCjk = try! NSRegularExpression(pattern: "([A-Za-z0-9])(\(cjk))")

    static func matches(_ regex: NSRegularExpression, in text: String) -> [String] {
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }

    /// 汉字和英文、数字之间补一个空格。对应 engine.tidy_spacing。
    static func tidySpacing(_ text: String) -> String {
        var s = text
        for regex in [cjkThenAlnum, alnumThenCjk] {
            s = regex.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length),
                                               withTemplate: "$1 $2")
        }
        return s
    }

    /// 历史和光标前文字里像标识符的名字（orders-service、deploy.sh、getUserById）。对应 engine.recent_names。
    static func recentNames(_ texts: [String], limit: Int = 30) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for t in texts {
            for m in matches(nameRegex, in: t) where seen.insert(m).inserted { out.append(m) }
        }
        return Array(out.suffix(limit))
    }

    // MARK: 去掉模型抄进来的输入框原有文字

    /// 模型偶尔把输入框里已有的字也写进结果（比如光标前是「这个版本已经发布了，」、打 nikeyishishi，
    /// luna 输出「这个版本已经发布了，你可以试试」，一回车前文就又上屏一遍）。用户消息里已经写明前文在输入框里
    /// （prototype/echo_eval.py：luna 抄前文 9/36 → 4/36），这里再兜一次底：结果开头和光标前文字（或上一条输入记录）的结尾重合、而原始字母开头又对不上这段的拼音时，
    /// 去掉重合的部分；结果结尾和光标后文字的开头重合时同理。原始字母对得上（真的又打了一遍「哈哈」）就不动。
    /// 原型 engine.py 没有这一步：评测要看模型本身会不会抄。
    static func stripEchoedContext(_ text: String, raw: String, before: String, lastHistory: String, after: String) -> String {
        let letters = pinyinLetters(raw)
        var out = text
        for context in [before, lastHistory] {
            let c = context.trimmingCharacters(in: .whitespacesAndNewlines)
            // 模型可能把前文末尾的标点换掉（「…了，」抄成「…了。」），也试试去掉末尾标点的前文
            let variants = [c, String(c.reversed().drop(while: isSeparator).reversed())]
            guard let overlap = variants.compactMap({ longestOverlap(endOf: $0, startOf: out) }).max(by: { $0.count < $1.count }),
                  isEcho(overlap, letters, atEnd: false) else { continue }
            out = String(out.dropFirst(overlap.count).drop(while: isSeparator))
            break
        }
        let a = after.trimmingCharacters(in: .whitespacesAndNewlines)
        if let overlap = longestOverlap(endOf: out, startOf: a), isEcho(overlap, letters, atEnd: true) {
            out = String(out.dropLast(overlap.count))
        }
        return out
    }

    /// 重合的这段是抄的：里面有汉字（光标前有「user-service」、打 user svc 时模型照前文补全名字，这是对的，不能去掉），
    /// 而且原始字母对不上它的拼音
    private static func isEcho(_ overlap: String, _ letters: String, atEnd: Bool) -> Bool {
        overlap.unicodeScalars.contains(where: isCJK) && !typed(overlap, letters, atEnd: atEnd)
    }

    private static func isCJK(_ u: Unicode.Scalar) -> Bool {
        (0x3400...0x4DBF).contains(u.value) || (0x4E00...0x9FFF).contains(u.value) || (0xF900...0xFAFF).contains(u.value)
    }

    /// first 的结尾和 second 的开头重合的最长一段（至少 2 个字符）
    private static func longestOverlap(endOf first: String, startOf second: String) -> String? {
        var n = min(first.count, second.count)
        while n >= 2 {
            let piece = String(second.prefix(n))
            if first.hasSuffix(piece) { return piece }
            n -= 1
        }
        return nil
    }

    /// 这段字是不是用户这次真的打了：它的拼音和原始字母的开头（或结尾）差不多一样，允许几个字母的打错
    private static func typed(_ part: String, _ letters: String, atEnd: Bool) -> Bool {
        let p = pinyinLetters(part)
        guard !p.isEmpty else { return false }
        let piece = atEnd ? String(letters.suffix(p.count)) : String(letters.prefix(p.count))
        return editDistance(Array(piece), Array(p)) <= max(2, p.count / 4)
    }

    private static func isSeparator(_ ch: Character) -> Bool { ch.isPunctuation || ch.isWhitespace }

    /// 汉字转成不带声调的拼音字母，英文原样，都小写，只留字母（「信息 OK」→ xinxiok）
    static func pinyinLetters(_ s: String) -> String {
        let latin = s.applyingTransform(.mandarinToLatin, reverse: false) ?? s
        let plain = latin.applyingTransform(.stripDiacritics, reverse: false) ?? latin
        return String(plain.lowercased().filter { $0.isASCII && $0.isLetter })
    }

    private static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var cur = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return prev[b.count]
    }
}
