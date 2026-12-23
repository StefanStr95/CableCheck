import CableCheckCore
import CoreMIDI
import SwiftUI

struct TimecodeView: View {
    var body: some View {
        VStack(spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                LTCInputPanel()
                MTCInputPanel()
                    .environment(\.signalTint, Theme.mtc)
                ArtNetInputPanel()
                    .environment(\.signalTint, Theme.atc)
            }
            GeneratorPanel()
                .environment(\.signalTint, Theme.amber)
            Spacer(minLength: 0)
        }
        .padding(12)
    }
}

/// Readout plus status row, shared by the LTC and MTC readers.
struct ReaderBody: View {
    let reading: TimecodeReading
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TimecodeReadout(text: reading.timecode?.string(drop: reading.drop) ?? "--:--:--:--",
                            color: color, lit: reading.status != .idle)
            HStack(spacing: 14) {
                StatusLamp(label: "RUN", on: reading.status == .running, color: Theme.green)
                StatusLamp(label: "STILL", on: reading.status == .still, color: Theme.amber)
                if reading.drop && reading.timecode != nil {
                    Text("DF")
                        .font(Theme.label(10.5))
                        .foregroundStyle(Theme.amber)
                }
                Spacer()
                if !reading.detail.isEmpty {
                    Text(reading.detail)
                        .font(Theme.mono(10))
                        .foregroundStyle(Theme.dim)
                        .lineLimit(1)
                }
                if let measured = reading.measuredFPS {
                    Text(String(format: "%.3f", measured))
                        .font(Theme.mono(10))
                        .foregroundStyle(Theme.dim)
                }
                Text(reading.rate.map { "\($0.label) fps" } ?? "— fps")
                    .font(Theme.label(13))
                    .foregroundStyle(reading.status == .idle ? Theme.dim : Theme.value(color))
            }
        }
    }
}

struct LTCInputPanel: View {
    @EnvironmentObject private var audio: AudioEngine
    @EnvironmentObject private var timecode: TimecodeEngine

    var body: some View {
        Panel(title: "LTC IN", accessory: {
            HStack(spacing: 6) {
                FieldLabel("AUDIO INPUT")
                if audio.inputNames.isEmpty {
                    Text("No input device")
                        .font(Theme.label(10.5))
                        .foregroundStyle(Theme.dim)
                } else {
                    Picker("", selection: $audio.ltcInputChannel) {
                        Text("Off").tag(-1)
                        ForEach(audio.inputNames.indices, id: \.self) { index in
                            Text("Input \(index + 1)").tag(index)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 120)
                }
            }
        }) {
            ReaderBody(reading: timecode.ltcIn, color: Theme.green)
        }
    }
}

struct MTCInputPanel: View {
    @EnvironmentObject private var midi: MIDIEngine
    @EnvironmentObject private var timecode: TimecodeEngine

    var body: some View {
        Panel(title: "MTC IN", accessory: {
            HStack(spacing: 6) {
                FieldLabel("MIDI INPUT")
                Picker("", selection: $timecode.mtcInPort) {
                    Text("Any input").tag(MIDIUniqueID(0))
                    ForEach(midi.inputs) { port in
                        Text(port.isVirtual ? "\(port.name) (virtual)" : port.name).tag(port.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 180)
            }
        }) {
            ReaderBody(reading: timecode.mtcIn, color: Theme.mtc)
        }
    }
}

struct ArtNetInputPanel: View {
    @EnvironmentObject private var timecode: TimecodeEngine
    @EnvironmentObject private var dmx: DMXEngine

    var body: some View {
        Panel(title: "ART-NET IN", accessory: {
            if let error = dmx.artnetError {
                Text(error)
                    .font(Theme.label(10.5))
                    .foregroundStyle(Theme.red)
                    .lineLimit(1)
            } else {
                FieldLabel("UDP PORT \(String(dmx.artnetPort))")
            }
        }) {
            ReaderBody(reading: timecode.artIn, color: Theme.atc)
        }
    }
}

struct GeneratorPanel: View {
    @EnvironmentObject private var audio: AudioEngine
    @EnvironmentObject private var midi: MIDIEngine
    @EnvironmentObject private var timecode: TimecodeEngine

    var body: some View {
        Panel("GENERATOR · LTC + MTC + ART-NET OUT") {
            HStack(alignment: .top, spacing: 18) {
                VStack(alignment: .leading, spacing: 10) {
                    TimecodeReadout(text: timecode.generatorTC.string(drop: timecode.rate.isDrop), color: Theme.amber,
                                    lit: timecode.running || timecode.stillFrames)
                    HStack(spacing: 6) {
                        Button(Theme.legend("▶ RUN")) { timecode.run() }
                            .buttonStyle(HWButtonStyle(lit: timecode.running, color: Theme.green))
                        Button(Theme.legend("■ STOP")) { timecode.stop() }
                            .buttonStyle(HWButtonStyle(lit: !timecode.running))
                        Button(Theme.legend("⏮ LOCATE")) { timecode.locate() }
                            .buttonStyle(HWButtonStyle())
                        Spacer()
                        StatusLamp(label: "RUN", on: timecode.running, color: Theme.green)
                        StatusLamp(label: "STILL", on: !timecode.running && timecode.stillFrames, color: Theme.amber)
                    }
                }
                .frame(minWidth: 380, maxWidth: 520)

                settings
            }
        }
    }

    private var settings: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 11) {
            GridRow {
                FieldLabel("FORMAT")
                HStack(spacing: 4) {
                    KeyGroup {
                        ForEach(FrameRate.allCases) { rate in
                            Button(Theme.legend(rate.label)) { timecode.rate = rate }
                                .buttonStyle(HWButtonStyle(lit: timecode.rate == rate, compact: true))
                        }
                    }
                    Text("fps")
                        .font(Theme.label(10.5))
                        .foregroundStyle(Theme.dim)
                }
            }
            GridRow {
                FieldLabel("START")
                HStack(spacing: 8) {
                    TextField("01:00:00:00", text: $timecode.startText)
                        .onSubmit { timecode.locate() }
                        .insetField()
                        .frame(width: 112)
                    Text("Return or \(Theme.legend("LOCATE")) jumps here")
                        .font(Theme.label(10.5))
                        .foregroundStyle(Theme.dim)
                }
            }
            GridRow {
                FieldLabel("STOPPED")
                HStack(spacing: 8) {
                    Button(Theme.legend("STILL FRAMES")) { timecode.stillFrames.toggle() }
                        .buttonStyle(HWButtonStyle(lit: timecode.stillFrames, compact: true))
                    Text(timecode.stillFrames ? "keeps sending the current frame" : "outputs go silent")
                        .font(Theme.label(10.5))
                        .foregroundStyle(Theme.dim)
                }
            }
            GridRow {
                FieldLabel("LTC OUT")
                HStack(spacing: 8) {
                    Picker("", selection: Binding(get: { audio.ltcOutputChannel }, set: { audio.setLTCOutputChannel($0) })) {
                        Text("Off").tag(-1)
                        ForEach(audio.outputNames.indices, id: \.self) { index in
                            Text("Output \(index + 1)").tag(index)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 120)
                    Slider(value: Binding(get: { audio.ltcLevelDB }, set: { audio.ltcLevelDB = ($0 * 2).rounded() / 2 }),
                           in: -40...0)
                        .tint(Theme.value(Theme.amber))
                        .frame(width: 150)
                    Text(String(format: "%.1f dBFS", audio.ltcLevelDB))
                        .readout(Theme.amber, width: 90)
                }
            }
            GridRow {
                FieldLabel("MTC OUT")
                HStack(spacing: 8) {
                    Button(Theme.legend(timecode.mtcOutEnabled ? "ON" : "OFF")) { timecode.mtcOutEnabled.toggle() }
                        .buttonStyle(HWButtonStyle(lit: timecode.mtcOutEnabled, compact: true))
                    Picker("", selection: $timecode.mtcOutPort) {
                        Text("No port").tag(MIDIUniqueID(0))
                        ForEach(midi.outputs) { port in
                            Text(port.isVirtual ? "\(port.name) (virtual)" : port.name).tag(port.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 220)
                }
            }
            GridRow {
                FieldLabel("ART-NET OUT")
                HStack(spacing: 8) {
                    Button(Theme.legend(timecode.artOutEnabled ? "ON" : "OFF")) { timecode.artOutEnabled.toggle() }
                        .buttonStyle(HWButtonStyle(lit: timecode.artOutEnabled, compact: true))
                    TextField("broadcast", text: $timecode.artOutTarget)
                        .onSubmit { timecode.applyArtTarget() }
                        .insetField()
                        .frame(width: 150)
                    Text(timecode.artOutTarget.trimmingCharacters(in: .whitespaces) != timecode.artAppliedTarget ? "Return applies"
                         : timecode.artAppliedTarget.isEmpty ? "to every device on the network" : "to this address only")
                        .font(Theme.label(10.5))
                        .foregroundStyle(Theme.dim)
                }
            }
        }
    }
}
