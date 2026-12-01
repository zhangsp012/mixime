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

    /// 历史里反复出现（至少 3 次）的英文词和标识符。对应 History.frequent_terms。
    func frequentTerms(minCount: Int = 3, limit: Int = 200) -> [String] {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return [] }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT text FROM entries", -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var counts: [String: Int] = [:]
        var order: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let c = sqlite3_column_text(stmt, 0) else { continue }
            for tok in Text.matches(Text.tokenRegex, in: String(cString: c)) where tok.count >= 3 {
                if counts[tok] == nil { order.append(tok) }
                counts[tok, default: 0] += 1
            }
        }
        return order.filter { counts[$0]! >= minCount }
            .sorted { counts[$0]! > counts[$1]! }
            .prefix(limit).map { $0 }
    }

    /// ~/.mixime/terms/*.txt（install.sh 从 prototype/terms 复制过来）+ 历史高频词。
    func terms() -> [String] {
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
        for t in frequentTerms() where seen.insert(t).inserted { out.append(t) }
        return out
    }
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
