import SwiftUI

/// Seven-segment readout for timecode. Understands digits, "-", ":" and ";".
struct SevenSegmentDisplay: View {
    var text: String
    var color = Theme.green
    /// Off dims the lit segments, for a held or stale value.
    var lit = true
    /// Legends printed on the lens under each group of digits.
    var captions: [String] = []

    private static let segments: [Character: [Int]] = [
        "0": [0, 1, 2, 3, 4, 5], "1": [1, 2], "2": [0, 1, 6, 4, 3], "3": [0, 1, 6, 2, 3],
        "4": [5, 6, 1, 2], "5": [0, 5, 6, 2, 3], "6": [0, 5, 6, 4, 2, 3], "7": [0, 1, 2],
        "8": [0, 1, 2, 3, 4, 5, 6], "9": [0, 1, 2, 3, 5, 6], "-": [6],
    ]

    private static func isSeparator(_ character: Character) -> Bool {
        character == ":" || character == ";" || character == "."
    }

    /// Segment order: top, top right, bottom right, bottom, bottom left, top left, middle.
    private static func segment(_ index: Int, width w: CGFloat, height h: CGFloat, thickness t: CGFloat) -> Path {
        let gap = t * 0.14
        func horizontal(_ y: CGFloat) -> Path {
            let x0 = t / 2 + gap, x1 = w - t / 2 - gap
            var path = Path()
            path.addLines([CGPoint(x: x0, y: y), CGPoint(x: x0 + t / 2, y: y - t / 2), CGPoint(x: x1 - t / 2, y: y - t / 2),
                           CGPoint(x: x1, y: y), CGPoint(x: x1 - t / 2, y: y + t / 2), CGPoint(x: x0 + t / 2, y: y + t / 2)])
            path.closeSubpath()
            return path
        }
        func vertical(_ x: CGFloat, _ top: CGFloat, _ bottom: CGFloat) -> Path {
            let y0 = top + gap, y1 = bottom - gap
            var path = Path()
            path.addLines([CGPoint(x: x, y: y0), CGPoint(x: x + t / 2, y: y0 + t / 2), CGPoint(x: x + t / 2, y: y1 - t / 2),
                           CGPoint(x: x, y: y1), CGPoint(x: x - t / 2, y: y1 - t / 2), CGPoint(x: x - t / 2, y: y0 + t / 2)])
            path.closeSubpath()
            return path
        }
        switch index {
        case 0: return horizontal(t / 2)
        case 1: return vertical(w - t / 2, t / 2, h / 2)
        case 2: return vertical(w - t / 2, h / 2, h - t / 2)
        case 3: return horizontal(h - t / 2)
        case 4: return vertical(t / 2, h / 2, h - t / 2)
        case 5: return vertical(t / 2, t / 2, h / 2)
        default: return horizontal(h / 2)
        }
    }

    var body: some View {
        Canvas { context, size in
            let characters = Array(text)
            let digitWidth: CGFloat = 1, separatorWidth: CGFloat = 0.4, spacing: CGFloat = 0.28, height: CGFloat = 1.8
            let slant: CGFloat = 0.08
            var units = spacing * CGFloat(max(0, characters.count - 1)) + slant * height
            for character in characters {
                units += SevenSegmentDisplay.isSeparator(character) ? separatorWidth : digitWidth
            }
            let captionHeight: CGFloat = captions.isEmpty ? 0 : 13
            let digitsHeight = size.height - captionHeight
            let scale = min(size.width / units, digitsHeight / height)
            let h = height * scale
            var x = (size.width - units * scale) / 2 + slant * h
            let y = (digitsHeight - h) / 2

            var on = Path()
            var ghost = Path()
            // Left and right edge of each run of digits, measured at the bottom of the slanted digits.
            var groups: [(CGFloat, CGFloat)] = []
            var groupStart: CGFloat?
            for character in characters {
                let separator = SevenSegmentDisplay.isSeparator(character)
                let w = (separator ? separatorWidth : digitWidth) * scale
                let transform = CGAffineTransform(a: 1, b: 0, c: -slant, d: 1, tx: x, ty: y)
                if separator {
                    groupStart = nil
                } else if groupStart == nil {
                    groupStart = x
                    groups.append((x - slant * h, x + w - slant * h))
                } else {
                    groups[groups.count - 1].1 = x + w - slant * h
                }
                if separator {
                    let radius = 0.1 * scale
                    for dotY in character == "." ? [h * 0.92] : [h * 0.32, h * 0.68] {
                        let dot = Path(ellipseIn: CGRect(x: w / 2 - radius, y: dotY - radius, width: radius * 2, height: radius * 2))
                        on.addPath(dot.applying(transform))
                    }
                } else if character != " " {
                    let active = SevenSegmentDisplay.segments[character] ?? []
                    for index in 0..<7 {
                        let path = SevenSegmentDisplay.segment(index, width: w, height: h, thickness: 0.17 * scale).applying(transform)
                        if active.contains(index) { on.addPath(path) } else { ghost.addPath(path) }
                    }
                }
                x += w + spacing * scale
            }

            context.fill(ghost, with: .color(color.opacity(0.07)))
            context.drawLayer { layer in
                if lit {
                    layer.addFilter(.shadow(color: color.opacity(Theme.isModern ? 0.75 : 0.5),
                                            radius: scale * (Theme.isModern ? 0.14 : 0.09)))
                }
                layer.fill(on, with: .color(lit ? color : color.opacity(0.4)))
            }
            for (index, group) in groups.enumerated() where index < captions.count {
                let caption = Text(captions[index]).font(Theme.label(8.5)).foregroundColor(Theme.dim)
                context.draw(caption, at: CGPoint(x: (group.0 + group.1) / 2, y: size.height - 1), anchor: .bottom)
            }
        }
    }
}

/// Timecode readout in a recessed window. SonaCue's design sets it in plain white figures.
struct TimecodeReadout: View {
    let text: String
    var color = Theme.green
    var lit = true

    var body: some View {
        if Theme.isSonaCue {
            Text(text)
                .font(.system(size: 54, weight: .medium).monospacedDigit())
                .foregroundStyle(lit ? Theme.text : Theme.dim.opacity(0.6))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .frame(height: 62)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .padding(.horizontal, 14)
                .displayWindow(radius: 3)
        } else if Theme.isModern {
            SevenSegmentDisplay(text: text, color: color, lit: lit)
                .frame(height: 58)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .padding(.horizontal, 14)
                .displayWindow(radius: 3)
        } else {
            SevenSegmentDisplay(text: text, color: color, lit: lit, captions: ["HRS", "MIN", "SEC", "FRM"])
                .frame(height: 70)
                .frame(maxWidth: .infinity)
                .padding(.top, 13)
                .padding(.bottom, 7)
                .padding(.horizontal, 14)
                .displayWindow(radius: 3)
        }
    }
}

/// LED with a caption, for status rows.
struct StatusLamp: View {
    let label: String
    let on: Bool
    var color = Theme.green

    var body: some View {
        HStack(spacing: 5) {
            LED(on: on, color: color)
            Text(Theme.legend(label))
                .font(Theme.label(10.5))
                .foregroundStyle(on ? Theme.text : Theme.dim)
        }
    }
}

/// Segmented level meter. The upper part runs from 0 to -60 dBFS in 2 dB steps. Below it
/// a second, coarser part continues in 6 dB steps down to -144 dBFS, so that even the
/// faintest signal lights at least the bottom segment.
struct LEDMeter: View {
    var peakDB: Float
    var holdDB: Float

    static let kneeDB: Float = -60
    static let floorDB: Float = -144
    static let lowCount = 14
    static let highCount = 30
    static let count = lowCount + highCount
    static let gap: CGFloat = 1.5
    /// Alignment level (EBU R68): at and above it a segment is amber.
    static let alignmentDB: Float = -18
    /// The last 6 dB below full scale are red.
    static let hotDB: Float = -6

    /// Lower edge of a segment in dBFS.
    static func threshold(_ index: Int) -> Float {
        index < lowCount ? floorDB + Float(index) * 6 : kneeDB + Float(index - lowCount) * 2
    }

    static func segmentHeight(in height: CGFloat) -> CGFloat {
        (height - gap * CGFloat(count - 1)) / CGFloat(count)
    }

    /// Distance from the top of the meter to a level.
    static func y(_ db: Float, in height: CGFloat) -> CGFloat {
        let clamped = min(0, max(floorDB, db))
        let position = clamped >= kneeDB ? CGFloat(lowCount) + CGFloat(clamped - kneeDB) / 2 : CGFloat(clamped - floorDB) / 6
        let step = segmentHeight(in: height) + gap
        return height - position * step + (position > 0 ? gap / 2 : 0)
    }

    static func color(from low: Float) -> Color {
        low >= hotDB ? Theme.red : low >= alignmentDB ? Theme.amber : Theme.green
    }

    var body: some View {
        if Theme.isSonaCue { bar } else { segments }
    }

    /// One continuous bar on a grey track, on the same scale and with the same colours.
    private var bar: some View {
        Canvas { context, size in
            context.clip(to: Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 3))
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white.opacity(0.1)))
            // Even the faintest signal shows.
            let top = peakDB >= LEDMeter.floorDB ? min(size.height - 3, LEDMeter.y(peakDB, in: size.height)) : size.height
            for (low, high) in [(LEDMeter.floorDB, LEDMeter.alignmentDB), (LEDMeter.alignmentDB, LEDMeter.hotDB), (LEDMeter.hotDB, 0)] {
                let bottom = LEDMeter.y(low, in: size.height)
                let y = max(top, high == 0 ? 0 : LEDMeter.y(high, in: size.height))
                guard y < bottom else { continue }
                context.fill(Path(CGRect(x: 0, y: y, width: size.width, height: bottom - y)), with: .color(LEDMeter.color(from: low)))
            }
            if holdDB >= LEDMeter.floorDB {
                let y = min(size.height - 2, LEDMeter.y(holdDB, in: size.height))
                context.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 2)), with: .color(LEDMeter.color(from: holdDB)))
            }
        }
    }

    private var segments: some View {
        Canvas { context, size in
            let segment = LEDMeter.segmentHeight(in: size.height)
            guard segment > 0 else { return }
            for index in 0..<LEDMeter.count {
                let low = LEDMeter.threshold(index)
                let high = index + 1 < LEDMeter.count ? LEDMeter.threshold(index + 1) : 0.001
                let isLit = peakDB >= low
                let isHold = holdDB >= low && holdDB < high
                let color = LEDMeter.color(from: low)
                let bottom = size.height - CGFloat(index) * (segment + LEDMeter.gap)
                let rect = CGRect(x: 0, y: bottom - segment, width: size.width, height: segment)
                context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(color.opacity(isLit || isHold ? 1 : 0.13)))
            }
        }
    }
}

/// dB labels that line up with `LEDMeter`.
struct MeterScale: View {
    private let marks: [Float] = [0, -6, -12, -18, -24, -36, -48, -60, -90, -120]

    var body: some View {
        Canvas { context, size in
            // On a short meter the marks get close: skip one rather than print two on top of each other.
            var lastY = -CGFloat.infinity
            for mark in marks {
                let y = LEDMeter.y(mark, in: size.height)
                guard y - lastY >= 11 else { continue }
                lastY = y
                let inset: CGFloat = Theme.isInstrument ? 8 : 2
                let label = Text(mark == 0 ? "0" : "\(Int(mark))").font(Theme.label(9.5)).foregroundColor(Theme.dim)
                context.draw(label, at: CGPoint(x: size.width - inset, y: min(size.height - 5, max(5, y))), anchor: .trailing)
                if Theme.isInstrument {
                    var tick = Path()
                    let tickY = min(size.height - 0.5, max(0.5, y.rounded() + 0.5))
                    tick.move(to: CGPoint(x: size.width - 5, y: tickY))
                    tick.addLine(to: CGPoint(x: size.width, y: tickY))
                    context.stroke(tick, with: .color(Theme.text.opacity(0.4)), lineWidth: 1)
                }
            }
        }
    }
}
