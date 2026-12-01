import Cocoa

/// 候选条上的一项
struct CandidateItem {
    let label: String       // 1、2、3…
    let text: String
    let comment: String     // 雾凇拼音有时会带注释（英文释义、emoji 说明等）
    let badge: String?      // "AI"：大模型给的整句；"EN"：本机识别出的英文原文
    let highlighted: Bool
}

/// 光标下方的横向候选条，样式接近系统输入法：编号 + 候选，当前项用强调色高亮，跟随深浅色。
final class CandidatePanel {
    private let panel: NSPanel
    private let view = CandidateView()

    init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        panel.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let background = NSVisualEffectView()
        background.material = .popover
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 10
        background.layer?.masksToBounds = true
        background.addSubview(view)
        panel.contentView = background
    }

    /// cursorRect：光标所在行的矩形（屏幕坐标）
    /// tail：候选条末尾的小字，比如「AI…」（模型在算）、「AI：在菜单里设置 key」
    func show(items: [CandidateItem], tail: String?, hasPrev: Bool, hasNext: Bool, near cursorRect: NSRect) {
        guard !items.isEmpty || tail != nil else { hide(); return }
        let size = view.update(items: items, tail: tail, hasPrev: hasPrev, hasNext: hasNext)
        view.frame = NSRect(origin: .zero, size: size)

        let screen = NSScreen.screens.first(where: { $0.frame.contains(cursorRect.origin) }) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var origin = NSPoint(x: cursorRect.minX, y: cursorRect.minY - size.height - 6)
        if origin.y < visible.minY { origin.y = cursorRect.maxY + 6 }  // 下面放不下就放上面
        origin.x = min(max(origin.x, visible.minX), visible.maxX - size.width)
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        view.needsDisplay = true
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
    }
}

private final class CandidateView: NSView {
    private struct Laid {
        let item: CandidateItem
        let rect: NSRect
        let label: NSAttributedString
        let text: NSAttributedString
        let badge: NSAttributedString?
        let comment: NSAttributedString?
    }

    private var laid: [Laid] = []
    private var tail: (NSAttributedString, NSPoint)?
    private var arrows: [(NSAttributedString, NSPoint)] = []

    private let outer: CGFloat = 5
    private let itemPadX: CGFloat = 8
    private let itemPadY: CGFloat = 5
    private let gap: CGFloat = 2
    private let textFont = NSFont.systemFont(ofSize: 17)
    private let labelFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    private let commentFont = NSFont.systemFont(ofSize: 12)
    private let badgeFont = NSFont.systemFont(ofSize: 9, weight: .bold)

    override var isFlipped: Bool { true }

    func update(items: [CandidateItem], tail tailText: String?, hasPrev: Bool, hasNext: Bool) -> NSSize {
        laid = []
        arrows = []
        let lineHeight = ceil(textFont.ascender - textFont.descender + textFont.leading)
        let rowHeight = lineHeight + itemPadY * 2
        var x = outer

        if hasPrev {
            let s = NSAttributedString(string: "‹", attributes: [.font: textFont, .foregroundColor: NSColor.tertiaryLabelColor])
            arrows.append((s, NSPoint(x: x + 2, y: outer + itemPadY)))
            x += s.size().width + 6
        }
        for item in items {
            let fg: NSColor = item.highlighted ? .white : (item.badge == "AI" ? .controlAccentColor : .labelColor)
            let labelColor: NSColor = item.highlighted ? NSColor.white.withAlphaComponent(0.75) : .secondaryLabelColor
            let label = NSAttributedString(string: item.label, attributes: [.font: labelFont, .foregroundColor: labelColor])
            let text = NSAttributedString(string: item.text, attributes: [.font: textFont, .foregroundColor: fg])
            let badge = item.badge.map { NSAttributedString(string: $0, attributes: [
                .font: badgeFont,
                .foregroundColor: item.highlighted ? NSColor.white.withAlphaComponent(0.85)
                    : ($0 == "AI" ? NSColor.controlAccentColor : NSColor.secondaryLabelColor),
            ]) }
            let comment = item.comment.isEmpty ? nil : NSAttributedString(string: item.comment, attributes: [
                .font: commentFont,
                .foregroundColor: item.highlighted ? NSColor.white.withAlphaComponent(0.75) : NSColor.tertiaryLabelColor,
            ])
            var w = itemPadX + label.size().width + 5 + text.size().width + itemPadX
            if let badge { w += 3 + badge.size().width }
            if let comment { w += 5 + comment.size().width }
            laid.append(Laid(item: item, rect: NSRect(x: x, y: outer, width: ceil(w), height: rowHeight),
                             label: label, text: text, badge: badge, comment: comment))
            x += ceil(w) + gap
        }
        if hasNext {
            let s = NSAttributedString(string: "›", attributes: [.font: textFont, .foregroundColor: NSColor.tertiaryLabelColor])
            arrows.append((s, NSPoint(x: x + 2, y: outer + itemPadY)))
            x += s.size().width + 8
        }
        tail = nil
        if let tailText {
            let s = NSAttributedString(string: tailText, attributes: [.font: commentFont, .foregroundColor: NSColor.tertiaryLabelColor])
            tail = (s, NSPoint(x: x + 4, y: outer + (rowHeight - s.size().height) / 2))
            x += s.size().width + 10
        }
        return NSSize(width: ceil(x + outer - gap), height: ceil(rowHeight + outer * 2))
    }

    override func draw(_ dirtyRect: NSRect) {
        for l in laid {
            if l.item.highlighted {
                NSColor.controlAccentColor.setFill()
                NSBezierPath(roundedRect: l.rect, xRadius: 6, yRadius: 6).fill()
            }
            let textHeight = l.text.size().height
            let baseY = l.rect.minY + (l.rect.height - textHeight) / 2
            var x = l.rect.minX + itemPadX
            // 编号和候选文字底部对齐
            l.label.draw(at: NSPoint(x: x, y: baseY + textHeight - l.label.size().height - 2))
            x += l.label.size().width + 5
            l.text.draw(at: NSPoint(x: x, y: baseY))
            x += l.text.size().width
            if let badge = l.badge {
                badge.draw(at: NSPoint(x: x + 3, y: baseY + 1))
                x += 3 + badge.size().width
            }
            if let comment = l.comment {
                comment.draw(at: NSPoint(x: x + 5, y: baseY + textHeight - comment.size().height - 2))
            }
        }
        for (s, p) in arrows { s.draw(at: p) }
        if let (s, p) = tail { s.draw(at: p) }
    }
}
