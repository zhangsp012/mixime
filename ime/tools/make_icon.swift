// 生成菜单栏图标 Resources/menuicon.tiff：一个「混」字，黑色模板图（系统会按深浅色自动反色）
// 用法见 ime/README.md，平时不需要重跑
import Cocoa

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "menuicon.tiff"
let image = NSImage(size: NSSize(width: 16, height: 16))
for scale in [1, 2] {
    let px = 16 * scale
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: 16, height: 16)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13.5, weight: .medium),
                                                .foregroundColor: NSColor.black]
    let s = NSAttributedString(string: "混", attributes: attrs)
    let size = s.size()
    s.draw(at: NSPoint(x: (16 - size.width) / 2, y: (16 - size.height) / 2))
    NSGraphicsContext.restoreGraphicsState()
    image.addRepresentation(rep)
}
try! image.tiffRepresentation!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
