import Foundation

/// Rime 引擎（librime）的薄封装。词库是雾凇拼音：
///   共享数据：App 里自带的 Contents/SharedSupport/rime-ice（含编译好的词典 build/）；
///            开发时没有就用 ~/.mixime/rime-ice
///   用户数据：~/.mixime/rime（用户词频、default.custom.yaml、按需编译的文件）
final class Rime {
    static let shared = Rime()

    struct Candidate {
        let text: String
        let comment: String
    }

    /// 一次按键之后 Rime 的状态
    struct State {
        var input = ""           // 原始字母（get_input）
        var preedit = ""         // 编码区要显示的文字（可能已经有选好的汉字）
        var caretUTF16 = 0       // 光标在 preedit 里的位置（UTF-16，给 setMarkedText 用）
        var selStart = 0         // > 0 表示前面已经手动选过词了
        var caret = 0            // 光标在原始输入（input）里的位置
        var confirmed = ""       // 已经选定的部分（preedit 里 selStart 之前的文字）
        var pending = ""         // 还没处理的部分（selStart 之后）：去掉 Rime 自动加的音节空格，用户的空格还原
        var candidates: [Candidate] = []
        var highlighted = 0
        var pageNo = 0
        var isLastPage = true
        var isComposing: Bool { !preedit.isEmpty }
    }

    // X11 键值和修饰键（Rime 用的是这一套）
    enum Key {
        static let space: Int32 = 0x20
        static let backSpace: Int32 = 0xff08
        static let tab: Int32 = 0xff09
        static let returnKey: Int32 = 0xff0d
        static let escape: Int32 = 0xff1b
        static let home: Int32 = 0xff50
        static let left: Int32 = 0xff51
        static let up: Int32 = 0xff52
        static let right: Int32 = 0xff53
        static let down: Int32 = 0xff54
        static let pageUp: Int32 = 0xff55
        static let pageDown: Int32 = 0xff56
        static let end: Int32 = 0xff57
        static let delete: Int32 = 0xffff
        static let shiftL: Int32 = 0xffe1
        static let shiftR: Int32 = 0xffe2
    }
    enum Mask {
        static let shift: Int32 = 1 << 0
        static let control: Int32 = 1 << 2
        static let alt: Int32 = 1 << 3
        static let release: Int32 = 1 << 30
    }

    private let api = rime_get_api()!
    private(set) var ready = false
    private var keep: [UnsafeMutablePointer<CChar>] = []  // 传给 Rime 的 C 字符串要一直活着

    private init() {}

    private func cString(_ s: String) -> UnsafePointer<CChar> {
        let p = strdup(s)!
        keep.append(p)
        return UnsafePointer(p)
    }

    /// 进程启动时调用一次。词库有变化时会重新编译（雾凇拼音大约 15 秒），没变化很快。
    func start() {
        guard !ready else { return }
        let base = Paths.dir
        let user = base.appendingPathComponent("rime")
        let logs = user.appendingPathComponent("logs")
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        // 只启用雾凇拼音全拼，其他方案不编译
        let custom = user.appendingPathComponent("default.custom.yaml")
        if !FileManager.default.fileExists(atPath: custom.path) {
            try? "patch:\n  schema_list:\n    - schema: rime_ice\n".write(to: custom, atomically: true, encoding: .utf8)
        }
        let bundled = Bundle.main.sharedSupportURL?.appendingPathComponent("rime-ice")
        let shared = bundled.flatMap { FileManager.default.fileExists(atPath: $0.appendingPathComponent("default.yaml").path) ? $0 : nil }
            ?? base.appendingPathComponent("rime-ice")

        var traits = RimeTraits()
        traits.data_size = Int32(MemoryLayout<RimeTraits>.size - MemoryLayout<Int32>.size)
        traits.shared_data_dir = cString(shared.path)
        traits.user_data_dir = cString(user.path)
        traits.distribution_name = cString("Mixime")
        traits.distribution_code_name = cString("mixime")
        traits.distribution_version = cString("0.2")
        traits.app_name = cString("rime.mixime")
        traits.min_log_level = 2  // 只记错误
        traits.log_dir = cString(logs.path)

        api.pointee.setup(&traits)
        api.pointee.initialize(&traits)
        if api.pointee.start_maintenance(0) != 0 {
            api.pointee.join_maintenance_thread()
        }
        ready = true
        Log.write("rime ready (shared data: \(bundled != nil && shared == bundled ? "bundled" : shared.path))")
    }

    func createSession() -> RimeSessionId {
        start()
        return api.pointee.create_session()
    }

    func destroy(_ session: RimeSessionId) {
        _ = api.pointee.destroy_session(session)
    }

    @discardableResult
    func processKey(_ session: RimeSessionId, _ keycode: Int32, _ mask: Int32 = 0) -> Bool {
        api.pointee.process_key(session, keycode, mask) != 0
    }

    /// Rime 决定上屏的文字（空格选词、数字选词把整句选完等），取一次就清掉。
    func takeCommit(_ session: RimeSessionId) -> String? {
        var commit = RimeCommit()
        commit.data_size = Int32(MemoryLayout<RimeCommit>.size - MemoryLayout<Int32>.size)
        guard api.pointee.get_commit(session, &commit) != 0 else { return nil }
        defer { _ = api.pointee.free_commit(&commit) }
        return commit.text.map { String(cString: $0) }
    }

    func state(_ session: RimeSessionId) -> State {
        var s = State()
        if let p = api.pointee.get_input(session) { s.input = String(cString: p) }
        s.caret = Int(api.pointee.get_caret_pos(session))
        var ctx = RimeContext()
        ctx.data_size = Int32(MemoryLayout<RimeContext>.size - MemoryLayout<Int32>.size)
        guard api.pointee.get_context(session, &ctx) != 0 else { return s }
        defer { _ = api.pointee.free_context(&ctx) }

        if let p = ctx.composition.preedit {
            let bytes = Array(UnsafeBufferPointer(start: UnsafeRawPointer(p).assumingMemoryBound(to: UInt8.self),
                                                  count: Int(ctx.composition.length)))
            s.preedit = String(decoding: bytes, as: UTF8.self)
            let caret = min(max(Int(ctx.composition.cursor_pos), 0), bytes.count)
            s.caretUTF16 = String(decoding: bytes[..<caret], as: UTF8.self).utf16.count
            let sel = min(max(Int(ctx.composition.sel_start), 0), bytes.count)
            s.selStart = sel
            s.confirmed = String(decoding: bytes[..<sel], as: UTF8.self)
            // Rime 在音节之间自动加空格；用户打的空格我们是当作分隔符 ' 交给 Rime 的，这里还原成空格
            s.pending = String(decoding: bytes[sel...], as: UTF8.self)
                .replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "'", with: " ")
        }
        let menu = ctx.menu
        s.highlighted = Int(menu.highlighted_candidate_index)
        s.pageNo = Int(menu.page_no)
        s.isLastPage = menu.is_last_page != 0
        if let list = menu.candidates {
            for i in 0..<Int(menu.num_candidates) {
                let c = list[i]
                s.candidates.append(Candidate(text: c.text.map { String(cString: $0) } ?? "",
                                              comment: c.comment.map { String(cString: $0) } ?? ""))
            }
        }
        return s
    }

    @discardableResult
    func selectOnPage(_ session: RimeSessionId, _ index: Int) -> Bool {
        api.pointee.select_candidate_on_current_page(session, index) != 0
    }

    /// 按 Rime 自己的规则把当前编码上屏（选定的部分 + 当前首选），结果用 takeCommit 取
    func commitComposition(_ session: RimeSessionId) {
        _ = api.pointee.commit_composition(session)
    }

    /// 把光标放到原始输入的第 pos 个字符处（← → 在拼音里移动时用）
    func setCaret(_ session: RimeSessionId, _ pos: Int) {
        api.pointee.set_caret_pos(session, max(0, pos))
    }

    func clear(_ session: RimeSessionId) {
        api.pointee.clear_composition(session)
    }

    func setOption(_ session: RimeSessionId, _ name: String, _ value: Bool) {
        api.pointee.set_option(session, name, value ? 1 : 0)
    }

    func isAsciiMode(_ session: RimeSessionId) -> Bool {
        api.pointee.get_option(session, "ascii_mode") != 0
    }
}
