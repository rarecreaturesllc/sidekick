// Render the Ocean Blue companion and a monochrome input-source template.
import AppKit

let destination = URL(fileURLWithPath: CommandLine.arguments[1])
func color(_ rgb: Int, _ alpha: CGFloat = 1) -> NSColor {
  NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
          blue: CGFloat(rgb & 255) / 255, alpha: alpha)
}

func render(_ file: String, _ draw: () -> Void) throws {
  let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
  draw()
  NSGraphicsContext.restoreGraphicsState()
  try image.representation(using: .png, properties: [:])!.write(to: destination.appendingPathComponent(file))
}

let disc = NSBezierPath(ovalIn: NSRect(x: 82, y: 82, width: 860, height: 860))
func eye(_ x: CGFloat) -> NSBezierPath {
  NSBezierPath(roundedRect: NSRect(x: x - 43, y: 448, width: 86, height: 145), xRadius: 43, yRadius: 43)
}

try render("icon.png") {
  NSGradient(colors: [color(0x86ffff), color(0x00cffa), color(0x0971fd), color(0x388bff), color(0xb5eaff)])!
    .draw(in: disc, angle: 90)
  NSGradient(colors: [color(0x1842ff, 0), color(0x1872ff, 0), color(0xc3ffff, 0.7)])!
    .draw(in: disc, relativeCenterPosition: .zero)
  color(0xf4ffff, 0.85).setStroke()
  disc.lineWidth = 8
  disc.stroke()
  for x: CGFloat in [418, 606] {
    NSGradient(starting: color(0x002580), ending: color(0x030f45))!.draw(in: eye(x), angle: 90)
    color(0xb8f1ff, 0.7).setFill()
    NSBezierPath(ovalIn: NSRect(x: x-26, y: 549, width: 16, height: 20)).fill()
  }
  for (x,y,w,h) in [(306.0,815.0,206.0,46.0), (759,247,135,28)] {
    let glint = NSBezierPath(ovalIn: NSRect(x: -w/2, y: -h/2, width: w, height: h))
    var transform = AffineTransform(translationByX: x, byY: y)
    transform.rotate(byDegrees: 35)
    glint.transform(using: transform)
    NSColor.white.withAlphaComponent(0.88).setFill()
    glint.fill()
  }
}

try render("template.png") {
  disc.windingRule = .evenOdd
  for x: CGFloat in [390, 634] {
    disc.append(NSBezierPath(roundedRect: NSRect(x: x-58, y: 391, width: 116, height: 242),
                             xRadius: 58, yRadius: 58))
  }
  NSColor.black.setFill()
  disc.fill()
}
