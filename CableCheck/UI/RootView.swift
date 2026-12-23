import SwiftUI

enum AppTab: String, CaseIterable, Identifiable {
    case audio = "AUDIO"
    case timecode = "TIMECODE"
    case osc = "OSC"
    case midi = "MIDI"
    case dmx = "DMX"
    case net = "NET"
    case ptp = "PTP"

    var id: String { rawValue }

    /// Colour of the signal the tab is about.
    var tint: Color {
        switch self {
        case .audio: return Theme.audio
        case .timecode: return Theme.green
        case .osc: return Theme.oscIn
        case .midi: return Theme.midiIn
        case .dmx: return Theme.dmxIn
        case .net: return Theme.netIn
        case .ptp: return Theme.ptp
        }
    }
}

struct RootView: View {
    @AppStorage("ui.tab") private var tab = AppTab.audio
    @AppStorage("ui.logHeight") private var logHeight = 210.0
    @AppStorage(Design.key) private var design = Design.instrument
    @State private var dragStart: Double?

    private static let headerHeight: CGFloat = 54
    private static let minContentHeight: CGFloat = 480
    private static let minLogHeight: CGFloat = 100

    var body: some View {
        // The views read the design while they build, so it is set first and the
        // whole tree is rebuilt when it changes.
        let _ = (Theme.design = design)
        GeometryReader { geometry in
            // The log may grow until the panel above reaches its minimum height.
            let maxLog = max(RootView.minLogHeight,
                             geometry.size.height - RootView.headerHeight - RootView.minContentHeight - 8)
            VStack(spacing: 0) {
                HeaderBar(tab: $tab)
                    .frame(height: RootView.headerHeight)
                Group {
                    switch tab {
                    case .audio: AudioView()
                    case .timecode: TimecodeView()
                    case .osc: OSCView()
                    case .midi: MIDIView()
                    case .dmx: DMXView()
                    case .net: NETView()
                    case .ptp: PTPView()
                    }
                }
                .environment(\.signalTint, tab.tint)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()

                SplitHandle()
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { drag in
                                let start = dragStart ?? logHeight
                                dragStart = start
                                logHeight = min(maxLog, max(RootView.minLogHeight, start - drag.translation.height))
                            }
                            .onEnded { _ in dragStart = nil }
                    )
                LogView()
                    .frame(height: min(maxLog, max(RootView.minLogHeight, logHeight)))
            }
        }
        .id(design)
        .tint(Theme.isSonaCue ? Color.white : nil)
        .background(Faceplate())
        .ignoresSafeArea(.container, edges: .top)
    }
}

/// Drag bar between the panels and the log.
struct SplitHandle: View {
    var body: some View {
        Faceplate(color: Theme.panel)
            .frame(height: 9)
            .overlay {
                if !Theme.isInstrument {
                    Capsule().fill(Theme.edge).frame(width: 46, height: 3)
                } else {
                    // Grip ridges.
                    HStack(spacing: 2) {
                        ForEach(0..<9, id: \.self) { _ in
                            Rectangle().fill(Color.black.opacity(0.7)).frame(width: 1, height: 4)
                        }
                    }
                }
            }
            .overlay(alignment: .top) { Groove() }
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
            }
    }
}

struct HeaderBar: View {
    @Binding var tab: AppTab

    var body: some View {
        HStack(spacing: 14) {
            if Theme.isSonaCue {
                Text("CableCheck")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(Theme.text)
                    .fixedSize()
            } else if Theme.isModern {
                VStack(alignment: .leading, spacing: 1) {
                    Text("CABLECHECK")
                        .font(Theme.mono(15, .heavy))
                        .tracking(3)
                        .foregroundStyle(Theme.text)
                    Text("SIGNAL TESTER")
                        .font(Theme.mono(8, .semibold))
                        .tracking(2.4)
                        .foregroundStyle(Theme.dim)
                }
            } else {
                HStack(spacing: 9) {
                    BrandMark()
                        .frame(width: 26, height: 26)
                    VStack(alignment: .leading, spacing: -3) {
                        Text("CABLECHECK")
                            .font(Theme.title(23))
                            .foregroundStyle(Theme.text)
                        Text("SIGNAL TESTER")
                            .font(Theme.label(8.5))
                            .tracking(0.9)
                            .foregroundStyle(Theme.dim)
                    }
                    .offset(y: 2)
                }
            }
            KeyGroup(spacing: 5) {
                ForEach(Array(AppTab.allCases.enumerated()), id: \.element) { index, item in
                    Button(Theme.legend(item.rawValue)) { tab = item }
                        .buttonStyle(HWButtonStyle(lit: tab == item))
                        .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                }
            }
            .fixedSize()
            Spacer(minLength: 0)
            HStack(spacing: 10) {
                ForEach([LogChannel.audio, .ltc, .mtc, .atc, .osc, .midi, .dmx, .net, .ptp]) { channel in
                    ActivityIndicator(channel: channel)
                        .help(channel.help)
                }
            }
            .fixedSize()
        }
        .padding(.leading, 86)
        .padding(.trailing, 16)
        .frame(maxHeight: .infinity)
        .background(Faceplate(color: Theme.panel))
        .overlay(alignment: .bottom) { Groove() }
    }
}

/// The socket from the app icon, as printed on the faceplate: an XLR face with its three pins.
struct BrandMark: View {
    var body: some View {
        Canvas { context, size in
            let side = min(size.width, size.height)
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = side / 2 - 1
            context.stroke(Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                                                  width: radius * 2, height: radius * 2)),
                           with: .color(Theme.text), lineWidth: 1.6)
            // Latch at the top.
            context.fill(Path(CGRect(x: center.x - side * 0.09, y: center.y - radius, width: side * 0.18, height: side * 0.13)),
                         with: .color(Theme.text))
            let pin = side * 0.085
            for (dx, dy) in [(-0.2, -0.04), (0.2, -0.04), (0.0, 0.2)] {
                let point = CGPoint(x: center.x + side * dx, y: center.y + side * dy)
                context.fill(Path(ellipseIn: CGRect(x: point.x - pin, y: point.y - pin, width: pin * 2, height: pin * 2)),
                             with: .color(Theme.text))
            }
        }
    }
}

/// IN and OUT lamps for one signal type.
struct ActivityIndicator: View {
    @EnvironmentObject private var activity: ActivityStore
    let channel: LogChannel

    var body: some View {
        VStack(spacing: 4) {
            Text(channel.rawValue)
                .font(Theme.label(Theme.isSonaCue ? 9.5 : 10))
                .foregroundStyle(Theme.isInstrument ? Theme.text : Theme.dim)
            HStack(spacing: 7) {
                lamp("IN", output: false, color: Theme.green)
                // The network clock is only listened to.
                if channel != .ptp { lamp("OUT", output: true, color: Theme.amber) }
            }
        }
    }

    private func lamp(_ label: String, output: Bool, color: Color) -> some View {
        HStack(spacing: 3) {
            LED(on: activity.lit.contains(ActivityKey(channel: channel, output: output)), color: color, size: 7)
            Text(label)
                .font(Theme.label(8.5))
                .foregroundStyle(Theme.dim)
        }
    }
}
