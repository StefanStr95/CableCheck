import AppKit
import SwiftUI

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: opacity)
    }
}

/// The two looks of the app, switched in the View menu.
enum Design: String, CaseIterable, Identifiable {
    /// A bench instrument: powder-coated faceplate, cream silkscreen, key caps and display
    /// windows. Colour is kept for the LEDs: green for inputs, amber for outputs, red for faults.
    case instrument
    /// A flat dark interface with cards and one accent colour per signal type.
    case modern

    static let key = "ui.design"

    var id: String { rawValue }
    var title: String { self == .instrument ? "Instrument" : "Modern" }
}

enum Theme {
    /// Set by `RootView` before it builds its content; the views below read it while they build.
    static var design = Design(rawValue: UserDefaults.standard.string(forKey: Design.key) ?? "") ?? .instrument
    static var isModern: Bool { design == .modern }

    private struct Palette {
        let background, panel, edge, inset, text, dim, green, amber, red: Color
    }

    private static let instrumentPalette = Palette(
        background: Color(hex: 0x2B2A27), panel: Color(hex: 0x232220), edge: Color(hex: 0xE4DCCA, opacity: 0.2),
        inset: Color(hex: 0x0B0A09), text: Color(hex: 0xE4DCCA), dim: Color(hex: 0x9D978A),
        green: Color(hex: 0x8AE234), amber: Color(hex: 0xFFA31F), red: Color(hex: 0xFF3B26))
    private static let modernPalette = Palette(
        background: Color(hex: 0x121417), panel: Color(hex: 0x1B1E23), edge: Color(hex: 0x2D323A),
        inset: Color(hex: 0x08090B), text: Color(hex: 0xDADEE5), dim: Color(hex: 0x7F8793),
        green: Color(hex: 0x39E075), amber: Color(hex: 0xFFB020), red: Color(hex: 0xFF4438))
    private static var palette: Palette { isModern ? modernPalette : instrumentPalette }

    /// Faceplate, or window background.
    static var background: Color { palette.background }
    /// Header and log toolbar; the card colour in the modern design.
    static var panel: Color { palette.panel }
    /// Printed rules and dividers.
    static var edge: Color { palette.edge }
    /// Glass of the display windows.
    static var inset: Color { palette.inset }
    static var text: Color { palette.text }
    static var dim: Color { palette.dim }
    static var green: Color { palette.green }
    static var amber: Color { palette.amber }
    static var red: Color { palette.red }

    /// Legend on a lit key.
    static var ink: Color { isModern ? .black : Color(hex: 0x1B1A18) }
    /// A key that shows a selection: warm backlight on the instrument, the accent in the modern design.
    static var keyLit: Color { isModern ? palette.amber : Color(hex: 0xF3E6C4) }
    /// Log filter keys for the two directions.
    static var filterLit: Color { isModern ? palette.text : keyLit }
    /// MTC reader.
    static var mtc: Color { isModern ? Color(hex: 0x2FD6B5) : palette.green }
    /// OSC inputs.
    static var oscIn: Color { isModern ? Color(hex: 0x45C8F0) : palette.green }
    /// MIDI: activity lamp, latched keys, and values that are sent.
    static var midiIn: Color { isModern ? Color(hex: 0xB28CFF) : palette.green }
    static var midiKey: Color { isModern ? Color(hex: 0xB28CFF) : keyLit }
    static var midiOut: Color { isModern ? Color(hex: 0xB28CFF) : palette.amber }
    static var atc: Color { isModern ? Color(hex: 0xC5E04A) : palette.green }
    static var dmxIn: Color { isModern ? Color(hex: 0xFF7FAE) : palette.green }
    static var netIn: Color { isModern ? Color(hex: 0x7EA2FF) : palette.green }
    /// The network clock.
    static var ptp: Color { isModern ? Color(hex: 0xE3CDA4) : palette.green }
    /// Key that sends LTC to an output.
    static var ltcKey: Color { isModern ? palette.green : palette.amber }

    static let capFace = LinearGradient(colors: [Color(hex: 0x4A4842), Color(hex: 0x383632)],
                                        startPoint: .top, endPoint: .bottom)
    /// Edge of something set into the faceplate: shadow on top, light below.
    static let recessEdge = LinearGradient(colors: [Color.black.opacity(0.75), Color.white.opacity(0.08)],
                                           startPoint: .top, endPoint: .bottom)

    /// Data: values, addresses and the log.
    static func mono(_ size: CGFloat, _ weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    /// Legends: DIN on the instrument, monospace in the modern design.
    static func label(_ size: CGFloat) -> Font {
        isModern ? mono((size - 0.5).rounded(.down), .semibold) : .custom("DINAlternate-Bold", fixedSize: size)
    }

    /// Section titles.
    static func title(_ size: CGFloat) -> Font {
        isModern ? mono(10, .bold) : .custom("DINCondensed-Bold", fixedSize: size)
    }

    /// Fine grain of the powder coat, tiled over the faceplate.
    static let grain: Image = {
        let side = 256
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        var seed: UInt32 = 0x2F6E_2B1D
        for index in 0..<(side * side) {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            let value = Double(seed >> 8) / Double(1 << 24)
            let alpha = UInt8(abs(value - 0.5) * 2 * 26)
            let level: UInt8 = value < 0.5 ? 0 : alpha
            pixels[index * 4] = level
            pixels[index * 4 + 1] = level
            pixels[index * 4 + 2] = level
            pixels[index * 4 + 3] = alpha
        }
        let image = pixels.withUnsafeMutableBytes { buffer -> CGImage? in
            CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
        guard let image else { return Image(nsImage: NSImage()) }
        return Image(nsImage: NSImage(cgImage: image, size: NSSize(width: side / 2, height: side / 2)))
    }()
}

extension LogChannel {
    /// Colour of the channel name in the log, and of its filter key when lit.
    var color: Color {
        guard Theme.isModern else { return Theme.text }
        switch self {
        case .audio: return Theme.amber
        case .ltc: return Theme.green
        case .mtc: return Theme.mtc
        case .atc: return Theme.atc
        case .osc: return Theme.oscIn
        case .midi: return Theme.midiIn
        case .dmx: return Theme.dmxIn
        case .net: return Theme.netIn
        case .ptp: return Theme.ptp
        case .system: return Theme.dim
        }
    }

    var keyColor: Color { Theme.isModern ? color : Theme.keyLit }
}

/// Coated metal surface; a flat colour in the modern design.
struct Faceplate: View {
    var color = Theme.background

    var body: some View {
        if Theme.isModern {
            color
        } else {
            color.overlay(Theme.grain.resizable(resizingMode: .tile))
        }
    }
}

/// Milled groove across the faceplate; a hairline in the modern design.
struct Groove: View {
    var body: some View {
        if Theme.isModern {
            Rectangle().fill(Theme.edge).frame(height: 1)
        } else {
            VStack(spacing: 0) {
                Rectangle().fill(Color.black.opacity(0.6)).frame(height: 1)
                Rectangle().fill(Color.white.opacity(0.07)).frame(height: 1)
            }
        }
    }
}

/// A group of controls: under a printed title and rule, or on a card in the modern design.
struct Panel<Accessory: View, Content: View>: View {
    let title: String
    var fillHeight = false
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: Theme.isModern ? 8 : 10) {
                if Theme.isModern {
                    Text(title)
                        .font(Theme.title(10))
                        .tracking(1.6)
                        .foregroundStyle(Theme.dim)
                    Spacer(minLength: 8)
                } else {
                    Text(title)
                        .font(Theme.title(17))
                        .foregroundStyle(Theme.text)
                        .fixedSize()
                        .offset(y: 2)
                    PanelRule()
                }
                accessory()
            }
            .frame(height: 20)
            content()
        }
        .frame(maxWidth: .infinity, maxHeight: fillHeight ? .infinity : nil, alignment: .topLeading)
        .padding(12)
        .background {
            if Theme.isModern {
                RoundedRectangle(cornerRadius: 8).fill(Theme.panel)
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.edge, lineWidth: 1))
            }
        }
    }
}

/// Printed line that runs from the title and ends in a short tick.
struct PanelRule: View {
    var body: some View {
        Canvas { context, size in
            var path = Path()
            let y = (size.height / 2).rounded() + 0.5
            path.move(to: CGPoint(x: 0, y: y))
            path.addLine(to: CGPoint(x: size.width - 0.5, y: y))
            path.addLine(to: CGPoint(x: size.width - 0.5, y: y + 5))
            context.stroke(path, with: .color(Theme.text.opacity(0.32)), lineWidth: 1)
        }
        .frame(height: 12)
        .frame(maxWidth: .infinity)
    }
}

extension Panel where Accessory == EmptyView {
    init(_ title: String, fillHeight: Bool = false, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, fillHeight: fillHeight, accessory: { EmptyView() }, content: content)
    }
}

struct LED: View {
    var on: Bool
    var color = Theme.green
    var size: CGFloat = 8

    var body: some View {
        if Theme.isModern {
            Circle()
                .fill(on ? color : color.opacity(0.14))
                .frame(width: size, height: size)
                .overlay(Circle().strokeBorder(Color.black.opacity(0.5), lineWidth: 0.5))
                .shadow(color: on ? color.opacity(0.9) : .clear, radius: on ? size * 0.6 : 0)
        } else {
            Circle()
                .fill(Color.black)
                .overlay(Circle().fill(on ? color : color.opacity(0.17)).padding(1))
                .overlay(alignment: .topLeading) {
                    Circle()
                        .fill(Color.white.opacity(on ? 0.6 : 0.12))
                        .frame(width: size * 0.26, height: size * 0.26)
                        .offset(x: size * 0.24, y: size * 0.2)
                }
                .overlay(Circle().strokeBorder(Color(hex: 0x6B675F), lineWidth: 0.75).padding(-0.75))
                .frame(width: size, height: size)
                .shadow(color: on ? color.opacity(0.6) : .clear, radius: size * 0.4)
        }
    }
}

/// Caption above or beside a control.
struct FieldLabel: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(Theme.isModern ? Theme.mono(9, .semibold) : Theme.label(10.5))
            .tracking(Theme.isModern ? 1 : 0)
            .foregroundStyle(Theme.dim)
            .fixedSize()
    }
}

/// Body of a key: a dark cap, or a backlit one when `lit`.
struct KeyCap: View {
    var lit = false
    var color = Theme.keyLit
    var pressed = false
    var radius: CGFloat = 3

    var body: some View {
        if Theme.isModern {
            let shape = RoundedRectangle(cornerRadius: radius + 2)
            shape.fill(lit ? color : Color(hex: 0x262A31))
                .overlay(shape.strokeBorder(lit ? color : Theme.edge, lineWidth: 1))
                .shadow(color: lit ? color.opacity(0.55) : .clear, radius: 5)
                .opacity(pressed ? 0.6 : 1)
        } else {
            let shape = RoundedRectangle(cornerRadius: radius)
            ZStack {
                // Gap between the cap and the faceplate.
                RoundedRectangle(cornerRadius: radius + 1).fill(Color.black.opacity(0.8)).padding(-1)
                if lit {
                    shape.fill(color)
                    shape.fill(LinearGradient(colors: [.white.opacity(0.25), .clear, .black.opacity(0.16)],
                                              startPoint: .top, endPoint: .bottom))
                } else {
                    shape.fill(Theme.capFace)
                }
                shape.strokeBorder(LinearGradient(colors: [.white.opacity(lit ? 0.5 : 0.17), .white.opacity(0.02)],
                                                  startPoint: .top, endPoint: .bottom), lineWidth: 1)
            }
            .brightness(pressed ? -0.08 : 0)
            .shadow(color: lit ? color.opacity(0.3) : .clear, radius: 4)
        }
    }
}

/// Push button. `lit` shows a latched state.
struct HWButtonStyle: ButtonStyle {
    var lit = false
    var color = Theme.keyLit
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        KeyBody(configuration: configuration, lit: lit, color: color, compact: compact)
    }

    private struct KeyBody: View {
        @Environment(\.isEnabled) private var isEnabled
        let configuration: Configuration
        let lit: Bool
        let color: Color
        let compact: Bool

        var body: some View {
            configuration.label
                .font(Theme.isModern ? Theme.mono(compact ? 10 : 11, .bold) : Theme.label(compact ? 10.5 : 12))
                .foregroundStyle(lit ? Theme.ink : Theme.text)
                .opacity(isEnabled ? 1 : 0.35)
                .padding(.horizontal, compact ? 7 : 12)
                .padding(.vertical, compact ? 4 : 7)
                .frame(minWidth: compact ? 0 : 40)
                .background(KeyCap(lit: lit, color: color, pressed: configuration.isPressed))
                .offset(y: configuration.isPressed && !Theme.isModern ? 0.5 : 0)
                .contentShape(Rectangle())
        }
    }
}

extension View {
    /// Black glass set into the faceplate.
    func displayWindow(radius: CGFloat = 3) -> some View {
        let corner = Theme.isModern ? radius * 2 : radius
        return self
            .background(RoundedRectangle(cornerRadius: corner).fill(Theme.inset))
            .overlay(RoundedRectangle(cornerRadius: corner)
                .strokeBorder(Theme.isModern ? AnyShapeStyle(Theme.edge) : AnyShapeStyle(Theme.recessEdge), lineWidth: 1))
    }

    /// Shallow recess that groups a few controls.
    func recessed(radius: CGFloat = 3) -> some View {
        let corner = Theme.isModern ? radius + 2 : radius
        return self
            .background(RoundedRectangle(cornerRadius: corner)
                .fill(Theme.isModern ? Theme.inset.opacity(0.55) : Color.black.opacity(0.2)))
            .overlay(RoundedRectangle(cornerRadius: corner)
                .strokeBorder(Theme.recessEdge.opacity(Theme.isModern ? 0 : 0.55), lineWidth: 1))
    }

    /// Text input behind glass.
    func insetField(size: CGFloat = 11) -> some View {
        self
            .textFieldStyle(.plain)
            .font(Theme.mono(size))
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .displayWindow(radius: 2)
    }

    /// Numeric value next to a control: in its own small window on the instrument,
    /// plain coloured text in the modern design. `width` is the outer width.
    @ViewBuilder
    func readout(_ color: Color = Theme.amber, width: CGFloat, alignment: Alignment = .trailing) -> some View {
        if Theme.isModern {
            self
                .font(Theme.mono(11, .semibold))
                .foregroundStyle(color)
                .lineLimit(1)
                .frame(width: width, alignment: alignment)
        } else {
            self
                .font(Theme.mono(11, .semibold))
                .foregroundStyle(color)
                .lineLimit(1)
                .frame(width: width - 12, alignment: alignment)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .displayWindow(radius: 2)
        }
    }

    /// Glass around a bar meter. The modern design draws the bar without it.
    @ViewBuilder
    func meterWindow() -> some View {
        if Theme.isModern {
            self
        } else {
            self.padding(3).displayWindow(radius: 2)
        }
    }

    /// Background of one meter or fader strip in the modern design; the instrument has none.
    @ViewBuilder
    func stripBackground() -> some View {
        if Theme.isModern {
            self.background(RoundedRectangle(cornerRadius: 5).fill(Theme.inset.opacity(0.55)))
        } else {
            self
        }
    }
}

/// A pad that reports press and release separately.
struct MomentaryPad<Label: View>: View {
    var lit: Bool
    var color = Theme.keyLit
    var onPress: () -> Void
    var onRelease: () -> Void
    @ViewBuilder var label: () -> Label

    @State private var down = false

    var body: some View {
        label()
            .foregroundStyle(lit || down ? Theme.ink : Theme.text)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(KeyCap(lit: lit || down, color: color, radius: 4))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if !down {
                            down = true
                            onPress()
                        }
                    }
                    .onEnded { _ in
                        down = false
                        onRelease()
                    }
            )
    }
}

/// Vertical fader. With `interactive` off it only displays a level.
struct VFader: View {
    @Binding var value: Double
    var interactive = true
    var color = Theme.amber

    var body: some View {
        GeometryReader { geometry in
            let capHeight: CGFloat = Theme.isModern ? (interactive ? 22 : 4) : (interactive ? 24 : 0)
            let travel = max(1, geometry.size.height - capHeight)
            let offset = (1 - CGFloat(value)) * travel
            ZStack(alignment: .top) {
                if Theme.isModern {
                    modernBody(height: geometry.size.height, capHeight: capHeight, offset: offset)
                } else if interactive {
                    // Printed scale beside the slot.
                    Canvas { context, size in
                        for step in 0...10 {
                            let y = (capHeight / 2 + travel * CGFloat(step) / 10).rounded() + 0.5
                            let long = step % 5 == 0
                            for side in [-1.0, 1.0] {
                                var tick = Path()
                                tick.move(to: CGPoint(x: size.width / 2 + side * 9, y: y))
                                tick.addLine(to: CGPoint(x: size.width / 2 + side * (long ? 20 : 15), y: y))
                                context.stroke(tick, with: .color(Theme.text.opacity(long ? 0.5 : 0.28)), lineWidth: 1)
                            }
                        }
                    }
                    Color.clear
                        .frame(width: 6)
                        .frame(maxHeight: .infinity)
                        .displayWindow(radius: 3)
                    FaderCap(color: color)
                        .frame(width: 30, height: capHeight)
                        .offset(y: offset)
                } else {
                    // LED bar.
                    Canvas { context, size in
                        let count = 24
                        let gap: CGFloat = 1.5
                        let height = (size.height - gap * CGFloat(count - 1)) / CGFloat(count)
                        let lit = Int((value * Double(count)).rounded())
                        for index in 0..<count {
                            let rect = CGRect(x: 0, y: size.height - CGFloat(index + 1) * height - CGFloat(index) * gap,
                                              width: size.width, height: height)
                            context.fill(Path(roundedRect: rect, cornerRadius: 1),
                                         with: .color(color.opacity(index < lit ? 1 : 0.13)))
                        }
                    }
                    .padding(3)
                    .frame(width: 20)
                    .frame(maxHeight: .infinity)
                    .displayWindow(radius: 2)
                }
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .gesture(interactive ? DragGesture(minimumDistance: 0).onChanged { drag in
                value = Double(min(1, max(0, 1 - (drag.location.y - capHeight / 2) / travel)))
            } : nil)
        }
    }

    @ViewBuilder
    private func modernBody(height: CGFloat, capHeight: CGFloat, offset: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 3)
            .fill(Theme.inset)
            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Theme.edge, lineWidth: 1))
            .frame(width: interactive ? 8 : 18)
            .frame(maxHeight: .infinity)
        RoundedRectangle(cornerRadius: 2)
            .fill(color.opacity(interactive ? 0.55 : 0.9))
            .frame(width: interactive ? 4 : 14, height: max(0, height - offset - capHeight / 2 - 2))
            .frame(maxHeight: .infinity, alignment: .bottom)
            .padding(.bottom, 2)
        if interactive {
            RoundedRectangle(cornerRadius: 3)
                .fill(LinearGradient(colors: [Color(hex: 0x4A505A), Color(hex: 0x2A2E35)], startPoint: .top, endPoint: .bottom))
                .overlay(Rectangle().fill(color).frame(height: 2))
                .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.black.opacity(0.6), lineWidth: 1))
                .frame(width: 34, height: capHeight)
                .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
                .offset(y: offset)
        }
    }
}

/// Ribbed fader knob with a coloured index line.
struct FaderCap: View {
    var color: Color

    var body: some View {
        RoundedRectangle(cornerRadius: 2)
            .fill(LinearGradient(colors: [Color(hex: 0x5A5750), Color(hex: 0x2E2C29), Color(hex: 0x45423D)],
                                 startPoint: .top, endPoint: .bottom))
            .overlay {
                VStack(spacing: 3) {
                    ForEach(0..<2, id: \.self) { _ in Rectangle().fill(Color.black.opacity(0.45)).frame(height: 1) }
                    Rectangle().fill(color).frame(height: 2)
                    ForEach(0..<2, id: \.self) { _ in Rectangle().fill(Color.black.opacity(0.45)).frame(height: 1) }
                }
                .padding(.horizontal, 1)
            }
            .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(Color.black.opacity(0.7), lineWidth: 1))
            .shadow(color: .black.opacity(0.55), radius: 2, y: 2)
    }
}

/// Number field with a stepper, clamped to `range`.
struct NumberField: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    var width: CGFloat = 44

    var body: some View {
        HStack(spacing: 2) {
            TextField("", value: Binding(get: { value }, set: { value = min(range.upperBound, max(range.lowerBound, $0)) }),
                      format: .number.grouping(.never))
                .multilineTextAlignment(.trailing)
                .insetField()
                .frame(width: width)
            Stepper("", value: $value, in: range)
                .labelsHidden()
        }
    }
}
