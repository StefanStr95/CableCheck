import SwiftUI

struct OSCView: View {
    var body: some View {
        VStack(spacing: 12) {
            OSCConnectionBar()
            HStack(alignment: .top, spacing: 12) {
                OSCControlPanel(direction: .output)
                OSCControlPanel(direction: .input)
            }
        }
        .padding(12)
    }
}

struct OSCConnectionBar: View {
    @EnvironmentObject private var osc: OSCEngine

    var body: some View {
        Panel("CONNECTION") {
            HStack(spacing: 10) {
                KeyGroup {
                    ForEach(OSCTransport.allCases) { transport in
                        Button(Theme.legend(transport.label)) { osc.setTransport(transport) }
                            .buttonStyle(HWButtonStyle(lit: osc.transport == transport, compact: true))
                            .help(transport.help)
                    }
                }
                .padding(.trailing, 6)

                LED(on: osc.listening, color: Theme.green)
                FieldLabel("LISTEN PORT")
                TextField("", value: $osc.listenPort, format: .number.grouping(.never))
                    .onSubmit { osc.applyNetwork() }
                    .insetField()
                    .frame(width: 64)

                if osc.transport != .udp {
                    LED(on: osc.tcpOut == .connected, color: Theme.amber)
                        .padding(.leading, 12)
                }
                FieldLabel("SEND TO")
                    .padding(.leading, osc.transport == .udp ? 12 : 0)
                TextField(osc.transport == .udp ? "host" : "host, or empty for clients", text: $osc.targetHost)
                    .onSubmit { osc.applyNetwork() }
                    .insetField()
                    .frame(width: 170)
                Text(":")
                    .font(Theme.label(13))
                    .foregroundStyle(Theme.dim)
                TextField("", value: $osc.targetPort, format: .number.grouping(.never))
                    .onSubmit { osc.applyNetwork() }
                    .insetField()
                    .frame(width: 64)
                Button(Theme.legend("APPLY")) { osc.applyNetwork() }
                    .buttonStyle(HWButtonStyle(compact: true))

                Spacer(minLength: 8)
                status
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        if !osc.statusText.isEmpty {
            Text(osc.statusText)
                .font(Theme.label(11))
                .foregroundStyle(Theme.red)
                .lineLimit(1)
        } else if osc.transport != .udp {
            Text(tcpText)
                .font(Theme.label(11))
                .foregroundStyle(tcpFailed ? Theme.red : Theme.dim)
                .lineLimit(1)
        } else {
            Text(Theme.legend("THIS MAC") + "  " + (osc.localAddresses.isEmpty ? "no network" : osc.localAddresses.joined(separator: "  ")))
                .font(Theme.mono(10))
                .foregroundStyle(Theme.dim)
                .lineLimit(1)
        }
    }

    private var tcpFailed: Bool {
        if case .failed = osc.tcpOut { return true }
        return false
    }

    private var tcpText: String {
        let clients = osc.tcpClients == 1 ? "1 CLIENT" : "\(osc.tcpClients) CLIENTS"
        switch osc.tcpOut {
        case .off: return Theme.legend("SENDING TO \(clients) ON THE LISTEN PORT")
        case .connecting: return Theme.legend("CONNECTING…   \(clients) IN")
        case .connected: return Theme.legend("CONNECTED   \(clients) IN")
        case let .failed(text): return Theme.legend("NOT CONNECTED") + ": " + Theme.caps(text)
        }
    }
}

struct OSCControlPanel: View {
    @EnvironmentObject private var osc: OSCEngine
    let direction: OSCControl.Direction

    var body: some View {
        Panel(title: direction == .output ? "OSC OUT" : "OSC IN", fillHeight: true, accessory: {
            HStack(spacing: 4) {
                Button(Theme.legend("RESET")) { osc.reset(direction) }
                    .buttonStyle(HWButtonStyle(compact: true))
                    .help(direction == .output
                          ? "Puts all faders and buttons back to rest. Nothing is sent."
                          : "Clears the received fader and button states")
                    .padding(.trailing, 6)
                Button(Theme.legend("+ FADER")) { osc.add(.fader, direction) }
                    .buttonStyle(HWButtonStyle(compact: true))
                Button(Theme.legend("+ BUTTON")) { osc.add(.button, direction) }
                    .buttonStyle(HWButtonStyle(compact: true))
            }
        }) {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 12) {
                    ScrollView(.horizontal) {
                        HStack(alignment: .top, spacing: 8) {
                            ForEach(osc.controls(.fader, direction)) { control in
                                OSCFaderStrip(control: control)
                            }
                        }
                        .padding(.bottom, 10)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: 8)], alignment: .leading, spacing: 8) {
                        ForEach(osc.controls(.button, direction)) { control in
                            OSCButtonCell(control: control)
                        }
                    }
                }
            }
        }
    }
}

private func oscValueText(_ control: OSCControl, _ normalised: Double) -> String {
    let value = control.scaled(normalised)
    return control.argumentType == .int ? "\(Int(value.rounded()))" : String(format: "%.3f", value)
}

struct OSCFaderStrip: View {
    @EnvironmentObject private var osc: OSCEngine
    let control: OSCControl

    var body: some View {
        let isOutput = control.direction == .output
        let color = isOutput ? Theme.amber : Theme.oscIn
        VStack(spacing: 7) {
            Text(oscValueText(control, osc.value(control.id)))
                .readout(color, width: 72, alignment: .center)
            VFader(value: Binding(get: { osc.value(control.id) }, set: { osc.setFader(control.id, $0) }),
                   interactive: isOutput, color: color)
                .frame(height: 150)
            OSCAddressRow(control: control)
        }
        .frame(width: 118)
        .padding(8)
        .recessed()
    }
}

struct OSCButtonCell: View {
    @EnvironmentObject private var osc: OSCEngine
    let control: OSCControl

    var body: some View {
        let isOutput = control.direction == .output
        let lit = osc.isLit(control)
        VStack(spacing: 7) {
            Group {
                if isOutput {
                    MomentaryPad(lit: lit, color: Theme.amber,
                                 onPress: { osc.press(control.id) }, onRelease: { osc.release(control.id) }) {
                        Text(Theme.legend(control.buttonMode == .toggle ? (lit ? "ON" : "OFF") : "PUSH"))
                            .font(Theme.label(12))
                    }
                } else {
                    if Theme.isSonaCue {
                        KeyCap(lit: lit, color: Theme.oscIn)
                    } else if Theme.isModern {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(lit ? Theme.oscIn : Theme.oscIn.opacity(0.08))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(lit ? Theme.oscIn : Theme.edge, lineWidth: 1))
                            .shadow(color: lit ? Theme.oscIn.opacity(0.7) : .clear, radius: 8)
                    } else {
                        // Lamp behind glass.
                        RoundedRectangle(cornerRadius: 2)
                            .fill(lit ? Theme.oscIn : Theme.oscIn.opacity(0.1))
                            .padding(4)
                            .displayWindow(radius: 3)
                            .shadow(color: lit ? Theme.oscIn.opacity(0.45) : .clear, radius: 6)
                    }
                }
            }
            .frame(height: 46)
            OSCAddressRow(control: control)
        }
        .padding(8)
        .recessed()
    }
}

/// Address field with the learn and settings buttons.
struct OSCAddressRow: View {
    @EnvironmentObject private var osc: OSCEngine
    let control: OSCControl
    @State private var showSettings = false

    var body: some View {
        VStack(spacing: 5) {
            TextField("/address", text: Binding(get: { control.address },
                                                set: { text in osc.update(control.id) { $0.address = text } }))
                .insetField(size: 10, code: true)
            HStack(spacing: 4) {
                if control.direction == .input {
                    Button(Theme.legend(osc.learning == control.id ? "WAITING…" : "LEARN")) {
                        osc.learning = osc.learning == control.id ? nil : control.id
                    }
                    .buttonStyle(HWButtonStyle(lit: osc.learning == control.id, color: Theme.oscIn, compact: true))
                }
                Spacer(minLength: 0)
                Button(Theme.legend("SETUP")) { showSettings = true }
                    .buttonStyle(HWButtonStyle(compact: true))
                    .popover(isPresented: $showSettings, arrowEdge: .bottom) {
                        OSCControlSettings(id: control.id)
                            .environmentObject(osc)
                    }
            }
        }
    }
}

struct OSCControlSettings: View {
    @EnvironmentObject private var osc: OSCEngine
    @Environment(\.dismiss) private var dismiss
    let id: UUID

    var body: some View {
        if let control = osc.controls.first(where: { $0.id == id }) {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow {
                    FieldLabel("ARGUMENT")
                    Picker("", selection: binding(control, \.argumentType)) {
                        Text("Float").tag(OSCControl.ArgumentType.float)
                        Text("Integer").tag(OSCControl.ArgumentType.int)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                GridRow {
                    FieldLabel(control.kind == .fader ? "BOTTOM" : "OFF VALUE")
                    TextField("", value: binding(control, \.minValue), format: .number)
                        .insetField()
                        .frame(width: 90)
                }
                GridRow {
                    FieldLabel(control.kind == .fader ? "TOP" : "ON VALUE")
                    TextField("", value: binding(control, \.maxValue), format: .number)
                        .insetField()
                        .frame(width: 90)
                }
                if control.kind == .button && control.direction == .output {
                    GridRow {
                        FieldLabel("MODE")
                        Picker("", selection: binding(control, \.buttonMode)) {
                            Text("Momentary").tag(OSCControl.ButtonMode.momentary)
                            Text("Toggle").tag(OSCControl.ButtonMode.toggle)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                }
                GridRow {
                    FieldLabel("")
                    Button(Theme.legend("REMOVE")) {
                        dismiss()
                        osc.remove(id)
                    }
                    .buttonStyle(HWButtonStyle(lit: true, color: Theme.red, compact: true))
                }
            }
            .padding(14)
            .frame(width: 280)
        }
    }

    private func binding<Value>(_ control: OSCControl, _ keyPath: WritableKeyPath<OSCControl, Value>) -> Binding<Value> {
        Binding(get: { control[keyPath: keyPath] },
                set: { value in osc.update(id) { $0[keyPath: keyPath] = value } })
    }
}
