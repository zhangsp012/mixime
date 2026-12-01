import Foundation

/// 候选条上的一个位置
enum Slot: Equatable {
    case ai
    case aiAlt     // 模型不确定时的第二种理解
    case english
    case raw       // 你打的原样字母（abc 标记）：ant、json 这种英文，gmail.com 这种带符号的，Rime 只会给中文
    case rime(Int) // Rime 第一页的第几个候选（Rime 原来的序号，选词时用它）
}

/// 「abc」原样字母候选排第几（0.9.19 起）：永远不排第 1（空格、回车照旧上屏第 1 个候选）。
/// 满足任一条排第 2，其余排第 5（5 比 6 好按）
enum RawRank {
    /// 排第 2 的原因；nil 表示排第 5
    static func reason(_ raw: String, learned: Bool) -> String? {
        if English.isWordCandidate(raw) { return "英文单词" }
        if learned { return "上次按原样上屏" }
        if hasSymbols(raw) { return "带符号" }
        if notPinyin(raw) { return "拆不成拼音" }
        return nil
    }

    /// 不含空格，且含 @ _ /，或者是「字母或数字 + . + 字母」（gmail.com、deploy.sh、user_id）
    static func hasSymbols(_ raw: String) -> Bool {
        guard !raw.contains(" ") else { return false }
        if raw.contains(where: { "@_/".contains($0) }) { return true }
        let c = Array(raw)
        guard c.count >= 3 else { return false }
        for i in 1..<(c.count - 1) where c[i] == "." {
            let before = c[i - 1], after = c[i + 1]
            if before.isASCII && (before.isLetter || before.isNumber) && after.isASCII && after.isLetter { return true }
        }
        return false
    }

    /// 不含空格、至少 3 个字母（撇号算音节分隔）、有元音、不能完整切分成拼音音节（json、gmail、app）。
    /// 没有元音的简拼（wsm）不算。代价：拼音打错（jintain）、词打到一半（nihaom）时也算，第 1 个候选不受影响
    static func notPinyin(_ raw: String) -> Bool {
        let s = raw.lowercased()
        guard !s.contains(" "), s.allSatisfy({ ($0.isASCII && $0.isLetter) || $0 == "'" }) else { return false }
        let letters = s.filter { $0 != "'" }
        guard letters.count >= 3, letters.contains(where: { "aeiou".contains($0) }) else { return false }
        return !Pinyin.isFull(s)
    }
}

enum CandidateOrder {
    /// 原样字母候选的基本条件：2～30 个字符、含字母（整句混打交给模型）。还没选过词、在第一页由调用方判断
    static func rawCandidate(_ r: String) -> String? {
        r.count >= 2 && r.count <= 30 && r.contains(where: \.isLetter) ? r : nil
    }

    /// 候选条上实际显示的顺序。
    /// - 模型结果排第 1，Rime 里和它一样的候选不重复显示；模型结果和英文原文一样时保持原文
    /// - 本机判断出是一整句英文时不显示 Rime 的候选（那是把字母当拼音拼出来的）
    /// - 原样字母排第 2 时，Rime 第 2 个及以后有一模一样的就不再显示 Rime 那个；Rime 已经排在第 1 就不显示原样字母；
    ///   排第 5 时，Rime 有一模一样的就不显示原样字母
    /// - 最多 9 个
    static func slots(ai aiText: String?, english englishText: String?, alt: String?,
                      rime: [String], raw: String?, learned: Bool) -> [Slot] {
        var slots: [Slot] = []
        if aiText != nil && aiText != englishText { slots.append(.ai) }
        if englishText != nil { slots.append(.english) }
        let altText = alt?.isEmpty == false ? alt : nil
        if let altText, altText != aiText, altText != englishText { slots.append(.aiAlt) }

        var rawAt: Int?        // 1：第 2 个；4：第 5 个
        var hiddenRime: Int?   // 原样字母排第 2 时，Rime 里一模一样的那个不再显示
        if let r = raw, r != aiText, r != englishText, r != altText {
            let same = rime.firstIndex(of: r)
            if RawRank.reason(r, learned: learned) != nil {
                if same != 0 { rawAt = 1; hiddenRime = same }
            } else if same == nil {
                rawAt = 4
            }
        }
        if englishText == nil {
            for (i, text) in rime.enumerated() where text != aiText && text != altText && i != hiddenRime {
                slots.append(.rime(i))
            }
        }
        if let rawAt { slots.insert(.raw, at: min(rawAt, slots.count)) }
        return Array(slots.prefix(9))
    }
}
