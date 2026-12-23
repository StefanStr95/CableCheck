import CableCheckCore
import SwiftUI

struct DMXView: View {
    var body: some View {
        VStack(spacing: 12) {
            DMXNetworkBar()
            HStack(alignment: .top, spacing: 12) {
                DMXInputPanel()
                DMXOutputPanel()
                    .frame(width: 470)
            }
        }
        .padding(12)
    }
}

/// How a level is written: 0...255, or percent.
private func dmxLevelText(_ level: Int, percent: Bool) -> String {
    percent ? "\(Int((Double(level) / 2.55).rounded()))" : "\(level)"
}

struct DMXNetworkBar: View {
    @EnvironmentObject private var dmx: DMXEngine

    var body: some View {
        Panel("NETWORK") {
            HStack(spacing: 10) {
                LED(on: dmx.artnetError == nil, color: Theme.green)
                FieldLabel("ART-NET  PORT \(String(dmx.artnetPort))")
                Button(Theme.legend("FIND NODES")) { dmx.findNodes() }
                    .buttonStyle(HWButtonStyle(compact: true))
                    .help("Sends an ArtPoll to the network. Nodes that answer are listed in the log.")

                LED(on: dmx.sacnError == nil, color: Theme.green)
                    .padding(.leading, 14)
                FieldLabel("sACN  PORT \(String(dmx.sacnPort))")
                FieldLabel("UNIVERSES")
                    .padding(.leading, 6)
                TextField("1-16", text: $dmx.sacnUniversesText)
                    .onSubmit { dmx.applyUniverses() }
                    .insetField()
                    .frame(width: 110)
                    .help("sACN universes to listen to by multicast, for example 1-16, 21. Packets sent straight to this Mac arrive in any case.")
                Button(Theme.legend("APPLY")) { dmx.applyUniverses() }
                    .buttonStyle(HWButtonStyle(compact: true))

                Spacer(minLength: 8)
                if let error = dmx.artnetError ?? dmx.sacnError {
                    Text(Theme.legend("CANNOT LISTEN") + ": " + Theme.caps(error))
                        .font(Theme.label(11))
                        .foregroundStyle(Theme.red)
                        .lineLimit(1)
                } else {
                    Text(Theme.legend("THIS MAC") + "  " + (dmx.localAddresses.isEmpty ? "no network" : dmx.localAddresses.joined(separator: "  ")))
                        .font(Theme.mono(10))
                        .foregroundStyle(Theme.dim)
                        .lineLimit(1)
                }
            }
        }
    }
}

struct DMXInputPanel: View {
    @EnvironmentObject private var dmx: DMXEngine
    @AppStorage("dmx.percent") private var percent = false
    @State private var hover: Int?

    var body: some View {
        Panel(title: "DMX IN", fillHeight: true, accessory: {
            HStack(spacing: 4) {
                Button(Theme.legend("LOG CHANGES")) { dmx.logChanges.toggle() }
                    .buttonStyle(HWButtonStyle(lit: dmx.logChanges, compact: true))
                    .help("Writes a log line when levels of a received universe change")
                Button(Theme.legend(percent ? "PERCENT" : "0-255")) { percent.toggle() }
                    .buttonStyle(HWButtonStyle(compact: true))
                    .help("Shows levels as 0 to 255 or in percent")
                    .padding(.trailing, 6)
                Button(Theme.legend("CLEAR")) { dmx.clearInput() }
                    .buttonStyle(HWButtonStyle(compact: true))
                    .help("Forgets every universe seen so far")
            }
        }) {
            if dmx.streams.isEmpty {
                VStack(spacing: 6) {
                    Text(Theme.legend("NO DMX RECEIVED"))
                        .font(Theme.label(13))
                    Text("Listening for Art-Net and sACN. Every universe that arrives appears here.")
                        .font(Theme.label(10.5))
                }
                .foregroundStyle(Theme.dim)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(dmx.streams) { stream in
                            Button {
                                dmx.selected = stream.key
                            } label: {
                                HStack(spacing: 5) {
                                    LED(on: stream.active, color: stream.sources > 1 ? Theme.red : Theme.dmxIn, size: 6)
                                    Text(Theme.legend("\(stream.key.proto.label) \(stream.key.universe)"))
                                }
                            }
                            .buttonStyle(HWButtonStyle(lit: dmx.selected == stream.key, compact: true))
                        }
                    }
                    .padding(.bottom, 2)
                }
                .scrollIndicators(.never)

                if let stream = dmx.streams.first(where: { $0.key == dmx.selected }) {
                    HStack(spacing: 14) {
                        Text(details(stream))
                            .font(Theme.mono(10))
                            .foregroundStyle(stream.active ? Theme.text : Theme.dim)
                            .lineLimit(1)
                        if stream.sources > 1 {
                            Text(Theme.legend("\(stream.sources) SOURCES"))
                                .font(Theme.label(10.5))
                                .foregroundStyle(Theme.red)
                                .help("More than one sender on this universe. Receivers will flicker between them or merge them.")
                        }
                        Spacer(minLength: 8)
                        Text(hoverText)
                            .font(Theme.mono(10, .semibold))
                            .foregroundStyle(Theme.dmxIn)
                    }
                    DMXGrid(levels: dmx.levels, percent: percent, lit: stream.active, hover: $hover)
                }
            }
        }
    }

    private func details(_ stream: DMXStreamInfo) -> String {
        guard stream.active else { return Theme.legend("LOST") + "   last from \(stream.sender)" }
        var parts = [Theme.legend("FROM") + " \(stream.sender)" + (dmx.isLocal(stream.sender) ? " (this Mac)" : "")]
        if !stream.name.isEmpty { parts.append("\"\(stream.name)\"") }
        parts.append("\(stream.channels) CH")
        if stream.packetsPerSecond > 0 { parts.append("\(Int(stream.packetsPerSecond)) /s") }
        if let priority = stream.priority { parts.append(Theme.legend("PRIORITY \(priority)")) }
        if stream.key.proto == .artnet { parts.append("NET:SUB:UNI \(ArtNet.addressText(stream.key.universe))") }
        return parts.joined(separator: "   ")
    }

    private var hoverText: String {
        guard let hover, hover < dmx.levels.count else { return "" }
        let level = Int(dmx.levels[hover])
        return "CH \(hover + 1) = \(level)  (\(Int((Double(level) / 2.55).rounded())) %)"
    }
}

/// All 512 channels of one universe, 32 to a row.
struct DMXGrid: View {
    let levels: [UInt8]
    let percent: Bool
    let lit: Bool
    @Binding var hover: Int?

    private static let columns = 32
    private static let rows = 16
    private static let leading: CGFloat = 30
    private static let top: CGFloat = 15

    private static func cell(in size: CGSize) -> CGSize {
        CGSize(width: max(1, (size.width - leading - 4) / CGFloat(columns)),
               height: max(1, (size.height - top - 4) / CGFloat(rows)))
    }

    var body: some View {
        Canvas { context, size in
            let cell = DMXGrid.cell(in: size)
            let color = Theme.dmxIn
            let fontSize: CGFloat = cell.width >= 21 ? (Theme.isSonaCue ? 9 : 9.5) : cell.width >= 18 ? 8.5 : 7.5
            var cache: [Int: GraphicsContext.ResolvedText] = [:]

            for column in 0..<DMXGrid.columns where column % 4 == 0 || column == DMXGrid.columns - 1 {
                let label = Text("\(column + 1)").font(Theme.mono(8)).foregroundColor(Theme.dim.opacity(0.8))
                context.draw(label, at: CGPoint(x: DMXGrid.leading + (CGFloat(column) + 0.5) * cell.width, y: DMXGrid.top - 3),
                             anchor: .bottom)
            }
            for row in 0..<DMXGrid.rows {
                let y = DMXGrid.top + CGFloat(row) * cell.height
                let label = Text("\(row * DMXGrid.columns + 1)").font(Theme.mono(8)).foregroundColor(Theme.dim.opacity(0.8))
                context.draw(label, at: CGPoint(x: DMXGrid.leading - 6, y: y + cell.height / 2), anchor: .trailing)

                for column in 0..<DMXGrid.columns {
                    let index = row * DMXGrid.columns + column
                    let rect = CGRect(x: DMXGrid.leading + CGFloat(column) * cell.width, y: y,
                                      width: cell.width, height: cell.height).insetBy(dx: 0.5, dy: 0.5)
                    guard index < levels.count else {
                        context.fill(Path(rect), with: .color(Color.white.opacity(0.015)))
                        continue
                    }
                    let level = Int(levels[index])
                    context.fill(Path(rect), with: .color(Color.white.opacity(index == hover ? 0.14 : 0.045)))
                    if level > 0 {
                        // A bar that rises with the level, behind the number.
                        let height = rect.height * CGFloat(level) / 255
                        context.fill(Path(CGRect(x: rect.minX, y: rect.maxY - height, width: rect.width, height: height)),
                                     with: .color(color.opacity(lit ? 0.34 : 0.14)))
                    }
                    let resolved: GraphicsContext.ResolvedText
                    if let cached = cache[level] {
                        resolved = cached
                    } else {
                        let text = Text(dmxLevelText(level, percent: percent))
                            .font(Theme.mono(fontSize, level > 0 ? .semibold : .regular))
                            .foregroundColor(level > 0 ? (lit ? color : color.opacity(0.5)) : Theme.dim.opacity(0.45))
                        resolved = context.resolve(text)
                        cache[level] = resolved
                    }
                    context.draw(resolved, at: CGPoint(x: rect.midX, y: rect.midY), anchor: .center)
                }
            }
        }
        .frame(minHeight: DMXGrid.top + 4 + CGFloat(DMXGrid.rows) * 13,
               maxHeight: DMXGrid.top + 4 + CGFloat(DMXGrid.rows) * 24)
        .overlay {
            GeometryReader { geometry in
                Color.clear
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        guard case let .active(point) = phase else {
                            hover = nil
                            return
                        }
                        let cell = DMXGrid.cell(in: geometry.size)
                        let column = Int((point.x - DMXGrid.leading) / cell.width)
                        let row = Int((point.y - DMXGrid.top) / cell.height)
                        let inside = point.x >= DMXGrid.leading && point.y >= DMXGrid.top
                            && (0..<DMXGrid.columns).contains(column) && (0..<DMXGrid.rows).contains(row)
                        let next = inside ? row * DMXGrid.columns + column : nil
                        if next != hover { hover = next }
                    }
            }
        }
        .padding(4)
        .displayWindow(radius: 3)
    }
}

struct DMXOutputPanel: View {
    @EnvironmentObject private var dmx: DMXEngine
    @AppStorage("dmx.percent") private var percent = false

    var body: some View {
        Panel(title: "DMX OUT", fillHeight: true, accessory: {
            HStack(spacing: 4) {
                Button(Theme.legend("− FADER")) { dmx.removeLastFader() }
                    .buttonStyle(HWButtonStyle(compact: true))
                    .disabled(dmx.faders.isEmpty)
                Button(Theme.legend("+ FADER")) { dmx.addFader() }
                    .buttonStyle(HWButtonStyle(compact: true))
            }
        }) {
            HStack(spacing: 8) {
                Button(Theme.legend(dmx.outEnabled ? "SENDING" : "OUTPUT OFF")) { dmx.setOutEnabled(!dmx.outEnabled) }
                    .buttonStyle(HWButtonStyle(lit: dmx.outEnabled, color: Theme.amber))
                    .help("Sends the universe 40 times a second. Always off when the app starts.")
                KeyGroup {
                    ForEach(DMXProtocol.allCases) { proto in
                        Button(Theme.legend(proto.label)) { dmx.outProtocol = proto }
                            .buttonStyle(HWButtonStyle(lit: dmx.outProtocol == proto, compact: true))
                    }
                }
                Spacer(minLength: 4)
                FieldLabel("UNIVERSE")
                NumberField(value: Binding(get: { dmx.outUniverse }, set: { dmx.outUniverse = $0 }),
                            range: dmx.outProtocol.universes, width: 56)
            }
            HStack(spacing: 8) {
                FieldLabel("SEND TO")
                TextField(dmx.outProtocol == .artnet ? "broadcast" : "multicast", text: $dmx.outTarget)
                    .onSubmit { dmx.applyTarget() }
                    .insetField()
                    .frame(width: 150)
                    .help("Address of one device. Empty sends to every device: broadcast for Art-Net, multicast for sACN.")
                if dmx.outTarget.trimmingCharacters(in: .whitespaces) != dmx.appliedTarget {
                    Text("Return applies")
                        .font(Theme.label(10.5))
                        .foregroundStyle(Theme.dim)
                }
                Spacer(minLength: 4)
                Text(dmx.outProtocol == .artnet ? "NET:SUB:UNI \(ArtNet.addressText(dmx.outUniverse))"
                     : dmx.appliedTarget.isEmpty ? Theme.legend("MULTICAST \(SACN.multicastGroup(universe: dmx.outUniverse))") : Theme.legend("UNICAST"))
                    .font(Theme.mono(10))
                    .foregroundStyle(Theme.dim)
            }

            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 6) {
                    ForEach(dmx.faders) { fader in
                        DMXFaderStrip(fader: fader, percent: percent)
                    }
                }
                .padding(.bottom, 10)
            }

            HStack(spacing: 8) {
                FieldLabel("ALL OTHERS")
                Slider(value: Binding(get: { Double(dmx.othersLevel) }, set: { dmx.othersLevel = Int($0.rounded()) }),
                       in: 0...255)
                    .tint(Theme.value(Theme.amber))
                    .help("Level of every channel that has no fader")
                Text(dmxLevelText(dmx.othersLevel, percent: percent) + (percent ? " %" : ""))
                    .readout(Theme.amber, width: 54)
            }
            HStack(spacing: 6) {
                FieldLabel("WALK")
                Button(Theme.legend("◀ PREV")) { dmx.walk(-1) }
                    .buttonStyle(HWButtonStyle(compact: true))
                Button(Theme.legend("NEXT ▶")) { dmx.walk(1) }
                    .buttonStyle(HWButtonStyle(compact: true))
                Text(dmx.walkChannel.map { "CH \($0)" } ?? Theme.legend("OFF"))
                    .readout(Theme.amber, width: 60, alignment: .center)
                    .help("One channel at full, step by step, to find what is patched where")
                Button(Theme.legend("OFF")) { dmx.walk(nil) }
                    .buttonStyle(HWButtonStyle(compact: true))
                    .disabled(dmx.walkChannel == nil)
                Spacer(minLength: 4)
                Button(Theme.legend("BLACKOUT")) { dmx.blackout() }
                    .buttonStyle(HWButtonStyle(lit: dmx.anythingUp, color: Theme.red, compact: true))
                    .help("Sets all 512 channels to zero. The output keeps sending.")
            }
        }
    }
}

struct DMXFaderStrip: View {
    @EnvironmentObject private var dmx: DMXEngine
    let fader: DMXFader
    let percent: Bool

    var body: some View {
        let level = dmx.level(fader.id)
        VStack(spacing: 6) {
            Text(dmxLevelText(level, percent: percent))
                .readout(Theme.amber, width: 46, alignment: .center)
            VFader(value: Binding(get: { Double(level) / 255 }, set: { dmx.setLevel(fader.id, Int(($0 * 255).rounded())) }),
                   color: Theme.amber)
                .frame(width: 46, height: 124)
            TextField("", value: Binding(get: { fader.channel }, set: { dmx.setChannel(fader.id, $0) }),
                      format: .number.grouping(.never))
                .multilineTextAlignment(.center)
                .insetField(size: 10)
                .frame(width: 46)
                .help("DMX channel of this fader, 1 to 512")
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 7)
        .recessed()
    }
}
