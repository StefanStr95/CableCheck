import CableCheckCore
import CoreMIDI
import SwiftUI

struct MIDIView: View {
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 12) {
                MIDIInputsPanel()
                MIDIVirtualPanel()
            }
            MIDIOutputPanel()
                .frame(width: 500)
        }
        .padding(12)
    }
}

struct MIDIInputsPanel: View {
    @EnvironmentObject private var midi: MIDIEngine

    var body: some View {
        Panel(title: "MIDI IN", fillHeight: true, accessory: {
            Button(Theme.legend("LOG CLOCK + MTC")) { midi.logRealtime.toggle() }
                .buttonStyle(HWButtonStyle(lit: midi.logRealtime, color: Theme.midiKey, compact: true))
                .help("Also log clock, active sensing and MTC quarter frames")
        }) {
            if let error = midi.errorText {
                Text(error)
                    .font(Theme.label(11))
                    .foregroundStyle(Theme.red)
            }
            if midi.inputs.isEmpty {
                Text(Theme.legend("NO MIDI INPUTS"))
                    .font(Theme.label(13))
                    .foregroundStyle(Theme.dim)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(midi.inputs) { port in
                            MIDIInputRow(port: port)
                        }
                    }
                }
            }
        }
    }
}

struct MIDIInputRow: View {
    @EnvironmentObject private var midi: MIDIEngine
    let port: MIDIPort

    var body: some View {
        let enabled = midi.isEnabled(port)
        HStack(spacing: 10) {
            LED(on: midi.activeInputs.contains(port.id), color: Theme.midiIn)
            Button(Theme.legend(enabled ? "ON" : "OFF")) { midi.setEnabled(port, !enabled) }
                .buttonStyle(HWButtonStyle(lit: enabled, color: Theme.midiKey, compact: true))
                .disabled(port.isVirtual)
            Text(port.name)
                .font(Theme.label(13))
                .foregroundStyle(enabled ? Theme.text : Theme.dim)
                .lineLimit(1)
            if port.isVirtual {
                Text(Theme.legend("VIRTUAL"))
                    .font(Theme.label(8.5))
                    .foregroundStyle(Theme.isInstrument ? Theme.dim : Theme.midiIn)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .overlay(RoundedRectangle(cornerRadius: Theme.isInstrument ? 0 : 3)
                        .strokeBorder((Theme.isInstrument ? Theme.dim : Theme.midiIn).opacity(0.7), lineWidth: 1))
            }
            Spacer(minLength: 8)
            if let bpm = midi.tempo[port.id] {
                Text(String(format: "%.1f BPM", bpm))
                    .readout(Theme.midiIn, width: 84)
                    .help("Tempo of the MIDI clock arriving on this input")
            }
            Text(midi.lastMessages[port.id] ?? "")
                .font(Theme.mono(10))
                .foregroundStyle(Theme.dim)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .recessed(spine: enabled ? Theme.midiIn : Color.white.opacity(0.3))
    }
}

struct MIDIVirtualPanel: View {
    @EnvironmentObject private var midi: MIDIEngine
    @State private var newName = ""

    var body: some View {
        Panel("VIRTUAL PORTS") {
            Text("Other apps on this Mac see each port as a MIDI input and output.")
                .font(Theme.label(10.5))
                .foregroundStyle(Theme.dim)
            ForEach(midi.virtualNames, id: \.self) { name in
                HStack(spacing: 10) {
                    Text(name)
                        .font(Theme.label(13))
                        .foregroundStyle(Theme.text)
                    Spacer()
                    Button(Theme.legend("REMOVE")) { midi.removeVirtualPort(name) }
                        .buttonStyle(HWButtonStyle(compact: true))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .recessed(spine: Theme.midiIn)
            }
            HStack(spacing: 8) {
                TextField("New port name", text: $newName)
                    .onSubmit(add)
                    .insetField()
                Button(Theme.legend("ADD PORT"), action: add)
                    .buttonStyle(HWButtonStyle(compact: true))
                    .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    private func add() {
        midi.addVirtualPort(newName)
        newName = ""
    }
}

struct MIDIOutputPanel: View {
    @EnvironmentObject private var midi: MIDIEngine

    var body: some View {
        Panel("MIDI OUT", fillHeight: true) {
            ScrollView(.vertical) {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 11) {
                    GridRow {
                        FieldLabel("PORT")
                        Picker("", selection: $midi.outPort) {
                            if midi.outputs.isEmpty { Text("No port").tag(MIDIUniqueID(0)) }
                            ForEach(midi.outputs) { port in
                                Text(port.isVirtual ? "\(port.name) (virtual)" : port.name).tag(port.id)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 280, alignment: .leading)
                    }
                    GridRow {
                        FieldLabel("CHANNEL")
                        NumberField(value: $midi.channel, range: 1...16)
                    }
                    GridRow {
                        FieldLabel("NOTE")
                        HStack(spacing: 10) {
                            NumberField(value: $midi.note, range: 0...127)
                            Text(MIDIText.noteName(midi.note))
                                .readout(Theme.midiOut, width: 44, alignment: .center)
                            FieldLabel("VEL")
                            NumberField(value: $midi.velocity, range: 1...127)
                            MomentaryPad(lit: false, color: Theme.midiOut, onPress: { midi.noteOn() }, onRelease: { midi.noteOff() }) {
                                Text(Theme.legend("PLAY")).font(Theme.label(12))
                            }
                            .frame(width: 76, height: 30)
                        }
                    }
                    GridRow {
                        FieldLabel("CONTROL")
                        HStack(spacing: 10) {
                            NumberField(value: $midi.ccNumber, range: 0...127)
                            Slider(value: Binding(get: { Double(midi.ccValue) },
                                                  set: { value in
                                                      let next = Int(value.rounded())
                                                      if next != midi.ccValue {
                                                          midi.ccValue = next
                                                          midi.sendCC()
                                                      }
                                                  }),
                                   in: 0...127)
                                .tint(Theme.value(Theme.midiOut))
                            Text("\(midi.ccValue)")
                                .readout(Theme.midiOut, width: 40)
                        }
                    }
                    GridRow {
                        FieldLabel("PROGRAM")
                        HStack(spacing: 10) {
                            NumberField(value: $midi.program, range: 0...127)
                            Button(Theme.legend("SEND")) { midi.sendProgram() }
                                .buttonStyle(HWButtonStyle(compact: true))
                        }
                    }
                    divider
                    GridRow {
                        FieldLabel("CLOCK")
                        HStack(spacing: 6) {
                            Button(Theme.legend(midi.clockRunning ? "ON" : "OFF")) { midi.setClockRunning(!midi.clockRunning) }
                                .buttonStyle(HWButtonStyle(lit: midi.clockRunning, color: Theme.midiKey, compact: true))
                                .help("Sends MIDI clock, 24 per quarter note")
                            TextField("", value: $midi.clockBPM, format: .number.precision(.fractionLength(0...1)))
                                .multilineTextAlignment(.trailing)
                                .insetField()
                                .frame(width: 56)
                            Stepper("", value: $midi.clockBPM, in: 20...300, step: 1)
                                .labelsHidden()
                            FieldLabel("BPM")
                            Spacer(minLength: 6)
                            Button(Theme.legend("START")) { midi.sendTransport(0xFA) }
                                .buttonStyle(HWButtonStyle(compact: true))
                            Button(Theme.legend("CONT")) { midi.sendTransport(0xFB) }
                                .buttonStyle(HWButtonStyle(compact: true))
                            Button(Theme.legend("STOP")) { midi.sendTransport(0xFC) }
                                .buttonStyle(HWButtonStyle(compact: true))
                        }
                    }
                    divider
                    GridRow {
                        FieldLabel("DEVICE ID")
                        HStack(spacing: 10) {
                            NumberField(value: $midi.showDevice, range: 0...127)
                            Text(midi.showDevice == 127 ? Theme.legend("ALL") : String(format: "%02X", midi.showDevice))
                                .readout(Theme.midiOut, width: 44, alignment: .center)
                                .help("127 addresses every device")
                            FieldLabel("FOR MSC AND MMC")
                        }
                    }
                    GridRow {
                        FieldLabel("MSC")
                        HStack(spacing: 8) {
                            Picker("", selection: $midi.mscFormat) {
                                ForEach(ShowControl.formats, id: \.code) { format in
                                    Text(String(format: "%02X  ", format.code) + format.name).tag(format.code)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 150)
                            FieldLabel("CUE")
                            TextField("1", text: Binding(get: { midi.mscCue }, set: { midi.mscCue = ShowControl.cleanCue($0) }))
                                .insetField()
                                .frame(width: 58)
                            FieldLabel("LIST")
                            TextField("", text: Binding(get: { midi.mscList }, set: { midi.mscList = ShowControl.cleanCue($0) }))
                                .insetField()
                                .frame(width: 46)
                        }
                    }
                    GridRow {
                        FieldLabel("")
                        HStack(spacing: 4) {
                            ForEach(MSCCommand.allCases) { command in
                                Button(Theme.legend(command.label)) { midi.sendMSC(command) }
                                    .buttonStyle(HWButtonStyle(compact: true))
                            }
                        }
                    }
                    GridRow {
                        FieldLabel("MMC")
                        HStack(spacing: 4) {
                            ForEach(MMCCommand.allCases) { command in
                                Button(Theme.legend(command.label)) { midi.sendMMC(command) }
                                    .buttonStyle(HWButtonStyle(compact: true))
                            }
                        }
                    }
                }
                .disabled(midi.outputs.isEmpty)
            }
        }
    }

    /// Thin line across both columns.
    private var divider: some View {
        Rectangle()
            .fill(Theme.isInstrument ? Theme.text.opacity(0.18) : Theme.edge)
            .frame(height: 1)
            .gridCellColumns(2)
    }
}
