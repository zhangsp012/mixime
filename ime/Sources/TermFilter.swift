import Foundation

/// 让模型筛「历史高频词」：每天最多一次，把还没判过的候选词（只有词，不发句子）交给当前的模型服务，
/// 留下产品名、人名、标识符、术语，去掉模型本来就认识的普通英文词（issue、review……）。
/// 写死的常用词表（TermCounter.commonEnglish）照样先筛一遍，这里是第二道（用户 2026-12-11：两个都要）。
/// 判断按词存在 ~/.mixime/term_filter.json（权限 600）：判过的词不再发；新出现的词判之前先留在词表里，第二天再判。
/// 想全部重判，删掉这个文件。config.json 的 filter_terms_with_model 设成 false 就不筛
final class TermFilter {
    static let shared = TermFilter(url: Paths.termFilter)

    struct State: Codable {
        var lastRun = ""               // 上次成功筛过的日期（yyyy-MM-dd，本地时间）
        var keep: [String: Bool] = [:]  // 小写的词 → 留不留
    }

    /// 一次最多发多少个词（一个词约 3 个 token，300 个词 luna 不到 $0.0001）
    static let batchLimit = 300

    private let url: URL
    private var state: State
    private var running = false
    private var lastFailure = Date.distantPast  // 失败后一小时内不重试
    private let lock = NSLock()

    init(url: URL) {
        self.url = url
        state = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
    }

    static func day(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    /// 按已有的判断筛：判过「不留」的去掉，没判过的先留着
    func apply(_ candidates: [String]) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return candidates.filter { state.keep[$0.lowercased()] != false }
    }

    func unjudged(_ candidates: [String]) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return candidates.filter { state.keep[$0.lowercased()] == nil }
    }

    var judgedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return state.keep.count
    }

    /// 记下模型这次的判断：发过去的词里，kept 里的留、其余不留
    func record(sent: [String], kept: [String], day: String) {
        lock.lock(); defer { lock.unlock() }
        let keptSet = Set(kept.map { $0.lowercased() })
        for word in sent { state.keep[word.lowercased()] = keptSet.contains(word.lowercased()) }
        state.lastRun = day
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// 今天还没筛过、有没判过的词时，在后台问一次模型（ask），判完调用 done（重建提示词）。
    /// 开不开、有没有 key、到没到每日上限由调用的地方先判断。返回这次有没有发出请求
    @discardableResult
    func runIfDue(candidates: [String], today: String = TermFilter.day(), now: Date = Date(),
                  ask: @escaping ([String]) async throws -> [String], done: @escaping () -> Void) -> Bool {
        lock.lock()
        let due = !running && state.lastRun != today && now.timeIntervalSince(lastFailure) > 3600
        let words = due ? Array(candidates.filter { state.keep[$0.lowercased()] == nil }.prefix(Self.batchLimit)) : []
        if !words.isEmpty { running = true }
        lock.unlock()
        guard !words.isEmpty else { return false }
        Task.detached {
            do {
                let kept = try await ask(words)
                self.record(sent: words, kept: kept, day: today)
                self.finish(failed: false)
                done()
            } catch {
                Log.write("terms filter failed: \(error.localizedDescription)")
                self.finish(failed: true)
            }
        }
        return true
    }

    private func finish(failed: Bool) {
        lock.lock(); defer { lock.unlock() }
        running = false
        if failed { lastFailure = Date() }
    }
}
