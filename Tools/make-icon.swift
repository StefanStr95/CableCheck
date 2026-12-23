import AppKit
import CoreGraphics
import CoreText

// Draws the CableCheck icon: a tester faceplate with an XLR socket and three pin LEDs showing "cable OK".
// Coordinates below are given top-down on a 1024 canvas and flipped by y().

let size = 1024
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

func y(_ value: CGFloat) -> CGFloat { CGFloat(size) - value }
func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255,
                                            CGFloat(hex & 0xFF) / 255, alpha])!
}
func gradient(_ stops: [(CGFloat, CGColor)]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: stops.map { $0.1 } as CFArray, locations: stops.map { $0.0 })!
}
func circle(_ cx: CGFloat, _ cy: CGFloat, _ r: CGFloat) -> CGRect {
    CGRect(x: cx - r, y: y(cy) - r, width: r * 2, height: r * 2)
}
/// Fills a circle with a top-to-bottom gradient.
func fillCircle(_ cx: CGFloat, _ cy: CGFloat, _ r: CGFloat, _ top: UInt32, _ bottom: UInt32) {
    ctx.saveGState()
    ctx.addEllipse(in: circle(cx, cy, r))
    ctx.clip()
    ctx.drawLinearGradient(gradient([(0, rgb(top)), (1, rgb(bottom))]),
                           start: CGPoint(x: cx, y: y(cy - r)), end: CGPoint(x: cx, y: y(cy + r)), options: [])
    ctx.restoreGState()
}

// Body
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let bodyPath = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 24, color: rgb(0x000000, 0.45))
ctx.addPath(bodyPath)
ctx.setFillColor(rgb(0x2B2A27))
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(bodyPath)
ctx.clip()
ctx.drawLinearGradient(gradient([(0, rgb(0x403E3A)), (1, rgb(0x222120))]),
                       start: CGPoint(x: 0, y: y(100)), end: CGPoint(x: 0, y: y(924)), options: [])
// Powder-coat grain.
var seed: UInt32 = 0x51ED_270B
func random() -> CGFloat {
    seed = seed &* 1_664_525 &+ 1_013_904_223
    return CGFloat(seed >> 8) / CGFloat(1 << 24)
}
for _ in 0..<90_000 {
    let px = 100 + random() * 824, py = 100 + random() * 824
    let light = random() > 0.5
    ctx.setFillColor(light ? rgb(0xFFFFFF, 0.035) : rgb(0x000000, 0.06))
    ctx.fill(CGRect(x: px, y: py, width: 2, height: 2))
}
// Bevel: light along the top edge, shade along the bottom.
ctx.addPath(bodyPath)
ctx.setLineWidth(10)
ctx.replacePathWithStrokedPath()
ctx.clip()
ctx.drawLinearGradient(gradient([(0, rgb(0xFFFFFF, 0.22)), (0.35, rgb(0xFFFFFF, 0.02)), (0.7, rgb(0x000000, 0.0)), (1, rgb(0x000000, 0.45))]),
                       start: CGPoint(x: 0, y: y(100)), end: CGPoint(x: 0, y: y(924)), options: [])
ctx.restoreGState()

// Pin LEDs with their printed numbers.
let ledY: CGFloat = 262
let ledXs: [CGFloat] = [352, 512, 672]
let cream: UInt32 = 0xE4DCCA
for (index, cx) in ledXs.enumerated() {
    // Glow on the faceplate.
    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()
    ctx.drawRadialGradient(gradient([(0, rgb(0x8AE234, 0.5)), (1, rgb(0x8AE234, 0))]),
                           startCenter: CGPoint(x: cx, y: y(ledY)), startRadius: 30,
                           endCenter: CGPoint(x: cx, y: y(ledY)), endRadius: 120, options: [])
    ctx.restoreGState()
    // Bezel.
    fillCircle(cx, ledY, 56, 0x8E8A82, 0x3F3D39)
    fillCircle(cx, ledY, 47, 0x0C0B0A, 0x0C0B0A)
    // Lens.
    ctx.saveGState()
    ctx.addEllipse(in: circle(cx, ledY, 41))
    ctx.clip()
    ctx.drawRadialGradient(gradient([(0, rgb(0xE9FFB5)), (0.45, rgb(0x9BEA3F)), (1, rgb(0x55A514))]),
                           startCenter: CGPoint(x: cx - 8, y: y(ledY - 10)), startRadius: 0,
                           endCenter: CGPoint(x: cx, y: y(ledY)), endRadius: 44, options: [.drawsAfterEndLocation])
    ctx.restoreGState()
    // Highlight.
    ctx.setFillColor(rgb(0xFFFFFF, 0.75))
    ctx.fillEllipse(in: CGRect(x: cx - 24, y: y(ledY - 12) + 2, width: 20, height: 13))

    // Number.
    let font = CTFontCreateWithName("DINAlternate-Bold" as CFString, 58, nil)
    let string = NSAttributedString(string: "\(index + 1)", attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): rgb(cream),
    ])
    let line = CTLineCreateWithAttributedString(string)
    let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    ctx.textPosition = CGPoint(x: cx - bounds.midX, y: y(388))
    CTLineDraw(line, ctx)
}

// XLR socket.
let sx: CGFloat = 512, sy: CGFloat = 640
// Shadow under the flange.
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 22, color: rgb(0x000000, 0.6))
ctx.setFillColor(rgb(0x55524C))
ctx.fillEllipse(in: circle(sx, sy, 212))
ctx.restoreGState()
// Flange, brushed nickel.
fillCircle(sx, sy, 212, 0xF1EEE7, 0x85827B)
fillCircle(sx, sy, 196, 0xB9B6AE, 0xDAD7CF)
// Lip into the housing.
fillCircle(sx, sy, 172, 0x33312E, 0x6A675F)
// Insert.
fillCircle(sx, sy, 160, 0x191817, 0x0D0C0B)
// Latch at the top of the flange.
let latch = CGRect(x: sx - 44, y: y(sy - 150), width: 88, height: 66)
ctx.saveGState()
ctx.addPath(CGPath(roundedRect: latch, cornerWidth: 12, cornerHeight: 12, transform: nil))
ctx.clip()
ctx.drawLinearGradient(gradient([(0, rgb(0xE9E6DE)), (1, rgb(0x8E8B84))]),
                       start: CGPoint(x: 0, y: latch.maxY), end: CGPoint(x: 0, y: latch.minY), options: [])
ctx.restoreGState()
ctx.addPath(CGPath(roundedRect: latch, cornerWidth: 12, cornerHeight: 12, transform: nil))
ctx.setStrokeColor(rgb(0x2A2826, 0.8))
ctx.setLineWidth(4)
ctx.strokePath()
// Pin contacts.
for (dx, dy) in [(-74.0, -22.0), (74.0, -22.0), (0.0, 84.0)] {
    let cx = sx + CGFloat(dx), cy = sy + CGFloat(dy)
    fillCircle(cx, cy, 36, 0x4A4843, 0x8E8A82)
    fillCircle(cx, cy, 28, 0x000000, 0x000000)
    // Glint of the contact inside.
    ctx.saveGState()
    ctx.addEllipse(in: circle(cx, cy, 28))
    ctx.clip()
    ctx.drawRadialGradient(gradient([(0, rgb(0xD9B25A, 0.9)), (1, rgb(0xD9B25A, 0))]),
                           startCenter: CGPoint(x: cx, y: y(cy + 16)), startRadius: 0,
                           endCenter: CGPoint(x: cx, y: y(cy + 16)), endRadius: 26, options: [])
    ctx.restoreGState()
}

let image = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: image)
let output = CommandLine.arguments[1]
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
