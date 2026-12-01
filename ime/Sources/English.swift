import Foundation
import NaturalLanguage

/// 在本机判断「你打的是不是一整句英文」，是的话第 1 个候选直接用原文，不用等模型。
/// 两个条件都满足才算：
///   1. 苹果自带的语言识别（NaturalLanguage）认为是英文，置信度 ≥ 0.85
///      ——拼音会被识别成荷兰语、印尼语、法语之类，「ta shi wo de」虽然每个词都在英文词典里也排除得掉
///   2. 每个词都是英文单词（查 macOS 自带的 /usr/share/dict/words，复数、-ed、-ing 也算）
///      ——「you can try zhegefangfa」语言识别也说是英文，但 zhegefangfa 查不到，排除
/// 至少 2 个词。单个词只有在不像拼音时雾凇拼音才给英文候选（token 有，ant、test 没有），
/// 所以输入法另外给一个「原样字母」候选，是英文单词时排第 2（见 isWordCandidate）。
enum English {
    private static let words: Set<String> = {
        guard let text = try? String(contentsOfFile: "/usr/share/dict/words", encoding: .utf8) else { return [] }
        return Set(text.lowercased().split(separator: "\n").map(String.init))
    }()

    private static func isWord(_ token: String) -> Bool {
        let t = token.lowercased().trimmingCharacters(in: .punctuationCharacters)
        if t.isEmpty { return true }  // 单独的标点
        if t.allSatisfy(\.isNumber) { return true }
        if words.contains(t) { return true }
        for suffix in ["s", "es", "ed", "d", "ing", "'s", "n't", "'re", "'ll", "'ve", "'m", "'d"] where t.hasSuffix(suffix) {
            if words.contains(String(t.dropLast(suffix.count))) { return true }
        }
        return false
    }

    /// 单个英文单词（至少 3 个字母）：原样字母候选排在第 2 位，像搜狗的英文候选
    static func isWordCandidate(_ text: String) -> Bool {
        !text.contains(" ") && text.count >= 3 && text.allSatisfy(\.isLetter) && isWord(text)
    }

    static func isSentence(_ text: String) -> Bool {
        let tokens = text.split(separator: " ").map(String.init)
        guard tokens.count >= 2, tokens.allSatisfy(isWord) else { return false }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        return (recognizer.languageHypotheses(withMaximum: 3)[.english] ?? 0) >= 0.85
    }

    /// 启动时在后台把词典读进来，免得第一次判断时卡一下
    static func warmUp() {
        DispatchQueue.global(qos: .utility).async { _ = words.count }
    }
}
