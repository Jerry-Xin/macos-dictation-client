import AppKit
import Foundation

// The Finder draws the two draggable items. Only the instructions and arrow
// are painted here, in points shared with the Finder layout.
let out = URL(fileURLWithPath: CommandLine.arguments[1])
let width = Int(CommandLine.arguments[2])!
let height = Int(CommandLine.arguments[3])!
let iconY = CGFloat(Int(CommandLine.arguments[4])!)
let center = CGFloat(width) / 2

func color(_ rgb: Int) -> NSColor {
    NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
            green: CGFloat((rgb >> 8) & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: 1)
}

func text(_ value: String, y: CGFloat, size: CGFloat, weight: NSFont.Weight, ink: Int) {
    let line = NSAttributedString(string: value, attributes: [
        .font: NSFont.systemFont(ofSize: size, weight: weight),
        .foregroundColor: color(ink)
    ])
    let box = line.size()
    precondition(box.width < CGFloat(width) - 36)
    line.draw(at: NSPoint(x: round(center - box.width / 2), y: round(CGFloat(height) - y - box.height / 2)))
}

for scale in [1, 2] {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width * scale, pixelsHigh: height * scale,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: width, height: height)
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    let rect = NSRect(origin: .zero, size: rep.size)
    NSGradient(starting: color(0xFFFFFF), ending: color(0xEDF8F6))!.draw(in: rect, angle: -90)
    text("安装 HeyType", y: 44, size: 25, weight: .bold, ink: 0x18212B)
    text("将左侧的 HeyType 拖入右侧的「应用程序」文件夹", y: 80, size: 14, weight: .regular, ink: 0x495B64)
    let y = CGFloat(height) - iconY
    let path = NSBezierPath()
    path.lineCapStyle = .round
    path.lineJoinStyle = .round
    path.lineWidth = 5
    path.move(to: NSPoint(x: center - 33, y: y))
    path.line(to: NSPoint(x: center + 43, y: y))
    path.move(to: NSPoint(x: center + 26, y: y + 17))
    path.line(to: NSPoint(x: center + 43, y: y))
    path.line(to: NSPoint(x: center + 26, y: y - 17))
    color(0x198570).setStroke()
    path.stroke()
    text("Drag HeyType to Applications", y: CGFloat(height) - 30, size: 13, weight: .medium, ink: 0x53696C)
    NSGraphicsContext.restoreGraphicsState()
    let file = out.appendingPathComponent(scale == 1 ? "guide.png" : "guide@2x.png")
    try rep.representation(using: .png, properties: [:])!.write(to: file)
}
