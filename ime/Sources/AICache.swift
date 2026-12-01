import Foundation

/// 模型结果的短时缓存，只在内存里（不写硬盘，输入法退出就没了）。
/// 打完一句、加个空格又删掉，回到同一句话时直接用上次的结果，不再请求模型（也不算花费）。
/// 只在主线程用。
final class AICache {
    static let capacity = 50
    static let lifetime: TimeInterval = 5 * 60

    private var entries: [String: (conversion: Conversion, time: Date)] = [:]
    private var order: [String] = []  // 存进来的先后，旧的在前

    /// 缓存的键：整句（原始字母 + 选定位置）加上所有会影响模型输出的东西。
    /// 同一句话打字过程中这些都不变，所以不影响命中；换了 App、窗口、前后文字或模型设置就不会拿到旧结果
    static func key(sentence: String, confirmed: String, app: String, window: String,
                    before: String, after: String, model: String) -> String {
        [sentence, confirmed, app, window, before, after, model].joined(separator: "\u{2}")
    }

    func get(_ key: String, now: Date = Date()) -> Conversion? {
        guard let hit = entries[key] else { return nil }
        guard now.timeIntervalSince(hit.time) < Self.lifetime else {
            remove(key)
            return nil
        }
        return hit.conversion
    }

    func put(_ key: String, _ conversion: Conversion, now: Date = Date()) {
        remove(key)
        entries[key] = (conversion, now)
        order.append(key)
        // 过期的和超出条数的都扔掉（最旧的先扔）
        while let oldest = order.first,
              order.count > Self.capacity || now.timeIntervalSince(entries[oldest]?.time ?? .distantPast) >= Self.lifetime {
            remove(oldest)
        }
    }

    var count: Int { entries.count }

    private func remove(_ key: String) {
        guard entries.removeValue(forKey: key) != nil else { return }
        order.removeAll { $0 == key }
    }
}
