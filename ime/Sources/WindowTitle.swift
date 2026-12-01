import ApplicationServices
import Cocoa

/// 读当前窗口的标题（比如 Claude、微信里的会话名，编辑器里的文件名），一起交给模型判断语境。
/// 用的是辅助功能接口，需要用户在「系统设置 → 隐私与安全性 → 辅助功能」里允许 Mixime。
/// 只读焦点窗口的标题，不读窗口里的其他内容；不截屏、不做 OCR。
///
/// 注意：系统按签名记这个权限。临时签名（ad-hoc）每次重新编译都会变，更新后要在系统设置里
/// 把 Mixime 删掉（选中后点「−」）再重新允许，否则开关看着开着，实际读不到。
enum WindowTitle {
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!

    static var trusted: Bool { AXIsProcessTrusted() }

    /// 弹系统的授权提示，并打开系统设置里的「辅助功能」页。
    /// 只在用户点菜单项或设置窗口里的按钮时调用，打字过程中绝不弹窗。
    static func requestPermission() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        if AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary) { return }
        NSWorkspace.shared.open(settingsURL)
    }

    /// 读某个 App 当前焦点窗口的标题。会阻塞（最多约 timeout 秒），所以只在后台线程调用。
    static func read(pid: pid_t, timeout: Float = 0.2) -> String? {
        guard trusted else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)  // App 卡住时不要一直等
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        var title: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &title) == .success,
              let text = title as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(120))
    }
}
