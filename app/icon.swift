// Рисует иконку AI Route Guard и собирает AppIcon.icns.
//   swift app/icon.swift <папка-вывода>
// Идея: щит, внутри — переключатель kill switch во включённом положении.

import AppKit

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
let S: CGFloat = 1024

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

func drawIcon() -> NSImage {
    let img = NSImage(size: NSSize(width: S, height: S))
    img.lockFocus()
    NSGraphicsContext.current?.imageInterpolation = .high

    // Основа по сетке macOS: 824×824 с отступом 100, скругление ~185.
    let body = NSRect(x: 100, y: 100, width: 824, height: 824)
    let squircle = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
    shadow.shadowBlurRadius = 28
    shadow.shadowOffset = NSSize(width: 0, height: -12)
    shadow.set()
    rgb(0x0B2E24).setFill()
    squircle.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors: [rgb(0x0A2A21), rgb(0x13533F), rgb(0x1F7A58)])!.draw(in: squircle, angle: 90)

    // Лёгкий блик сверху.
    NSGraphicsContext.saveGraphicsState()
    squircle.addClip()
    NSGradient(colors: [NSColor.white.withAlphaComponent(0.10), NSColor.white.withAlphaComponent(0)])!
        .draw(in: NSRect(x: 100, y: 560, width: 824, height: 364), angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // Щит.
    let shield = NSBezierPath()
    shield.move(to: NSPoint(x: 512, y: 800))
    shield.curve(to: NSPoint(x: 730, y: 724), controlPoint1: NSPoint(x: 590, y: 760), controlPoint2: NSPoint(x: 660, y: 736))
    shield.line(to: NSPoint(x: 730, y: 520))
    shield.curve(to: NSPoint(x: 512, y: 236), controlPoint1: NSPoint(x: 730, y: 380), controlPoint2: NSPoint(x: 640, y: 290))
    shield.curve(to: NSPoint(x: 294, y: 520), controlPoint1: NSPoint(x: 384, y: 290), controlPoint2: NSPoint(x: 294, y: 380))
    shield.line(to: NSPoint(x: 294, y: 724))
    shield.curve(to: NSPoint(x: 512, y: 800), controlPoint1: NSPoint(x: 364, y: 736), controlPoint2: NSPoint(x: 434, y: 760))
    shield.close()
    NSGraphicsContext.saveGraphicsState()
    let sh2 = NSShadow()
    sh2.shadowColor = NSColor.black.withAlphaComponent(0.30)
    sh2.shadowBlurRadius = 18
    sh2.shadowOffset = NSSize(width: 0, height: -8)
    sh2.set()
    NSGradient(colors: [rgb(0xFFFFFF), rgb(0xE3EFE9)])!.draw(in: shield, angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // Переключатель kill switch в положении «включено».
    let ink = rgb(0x0F4535)
    let pill = NSBezierPath(roundedRect: NSRect(x: 512 - 160, y: 520 - 84, width: 320, height: 168), xRadius: 84, yRadius: 84)
    ink.setFill()
    pill.fill()
    let knob = NSBezierPath(ovalIn: NSRect(x: 512 + 76 - 66, y: 520 - 66, width: 132, height: 132))
    NSGraphicsContext.saveGraphicsState()
    let sh3 = NSShadow()
    sh3.shadowColor = NSColor.black.withAlphaComponent(0.35)
    sh3.shadowBlurRadius = 10
    sh3.shadowOffset = NSSize(width: 0, height: -4)
    sh3.set()
    NSGradient(colors: [rgb(0x4CD964), rgb(0x2DB14F)])!.draw(in: knob, angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    img.unlockFocus()
    return img
}

func png(_ img: NSImage, _ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: px, height: px)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    img.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let icon = drawIcon()
let iconset = (out as NSString).appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(atPath: iconset)
try! FileManager.default.createDirectory(atPath: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try! png(icon, base).write(to: URL(fileURLWithPath: "\(iconset)/icon_\(base)x\(base).png"))
    try! png(icon, base * 2).write(to: URL(fileURLWithPath: "\(iconset)/icon_\(base)x\(base)@2x.png"))
}
try! png(icon, 1024).write(to: URL(fileURLWithPath: (out as NSString).appendingPathComponent("AppIcon-preview.png")))
print(iconset)
