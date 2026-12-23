import CableCheckCore
import SwiftUI

struct AudioView: View {
    var body: some View {
        VStack(spacing: 12) {
            AudioDeviceBar()
            HStack(alignment: .top, spacing: 12) {
                InputMetersPanel()
                OutputsPanel()
                    .frame(width: 480)
            }
        }
        .padding(12)
    }
}

struct AudioDeviceBar: View {
    @EnvironmentObject private var audio: AudioEngine

    var body: some View {
        Panel("INTERFACE") {
            HStack(spacing: 14) {
                Button(Theme.legend(audio.isRunning ? "ENGINE ON" : "ENGINE OFF")) { audio.toggle() }
                    .buttonStyle(HWButtonStyle(lit: audio.isRunning, color: Theme.green))

                FieldLabel("INPUT")
                Picker("", selection: Binding(get: { audio.inputUID }, set: { audio.selectInput($0) })) {
                    Text("None").tag(AudioEngine.noDevice)
                    ForEach(audio.inputDevices) { device in
                        Text("\(device.name)  ·  \(device.inputChannels) ch").tag(device.uid)
                    }
                }
                .labelsHidden()
                .frame(width: 250)
                rate(audio.inputRate, Theme.green)

                FieldLabel("OUTPUT")
                Picker("", selection: Binding(get: { audio.outputUID }, set: { audio.selectOutput($0) })) {
                    Text("None").tag(AudioEngine.noDevice)
                    ForEach(audio.outputDevices) { device in
                        Text("\(device.name)  ·  \(device.outputChannels) ch").tag(device.uid)
                    }
                }
                .labelsHidden()
                .frame(width: 250)
                rate(audio.outputRate, Theme.amber)

                Spacer(minLength: 0)
                if let error = audio.errorText {
                    Text(error)
                        .font(Theme.label(11))
                        .foregroundStyle(Theme.red)
                }
                if audio.micAccess == .denied {
                    Button(Theme.legend("NO MIC ACCESS · OPEN SETTINGS")) {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(HWButtonStyle(lit: true, color: Theme.red, compact: true))
                }
            }
        }
    }

    private func rate(_ value: Double, _ color: Color) -> some View {
        Text(audio.isRunning && value > 0 ? AudioEngine.rateText(value) : "—")
            .readout(color, width: 66, alignment: .center)
    }
}

// MARK: Inputs

struct InputMetersPanel: View {
    @EnvironmentObject private var audio: AudioEngine

    var body: some View {
        Panel(title: "INPUTS", fillHeight: true, accessory: {
            Button(Theme.legend("RESET PEAKS")) { audio.meters.resetPeaks() }
                .buttonStyle(HWButtonStyle(compact: true))
        }) {
            if audio.inputNames.isEmpty {
                Text(Theme.legend(audio.isRunning ? "NO INPUT DEVICE" : "ENGINE OFF"))
                    .font(Theme.label(13))
                    .foregroundStyle(Theme.dim)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                MeterBridge(meters: audio.meters, names: audio.inputNames, ltcChannel: audio.ltcInputChannel,
                            monitored: audio.monitored, onMonitor: { audio.toggleMonitor($0) })
            }
        }
    }
}

struct MeterBridge: View {
    @ObservedObject var meters: MeterStore
    let names: [String]
    let ltcChannel: Int
    let monitored: Set<Int>
    let onMonitor: (Int) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 4) {
            // Same vertical layout as a meter cell, so the scale lines up.
            VStack(spacing: 5) {
                Color.clear.frame(height: 7)
                MeterScale().frame(maxHeight: .infinity).padding(.vertical, Theme.isInstrument ? 3 : 0)
                Text(" ").font(Theme.mono(9))
                Text("dB").font(Theme.label(12)).foregroundStyle(Theme.dim)
                Button(Theme.legend("MON")) {}
                    .buttonStyle(HWButtonStyle(compact: true))
                    .hidden()
            }
            .frame(width: 34)
            .padding(.vertical, 6)

            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(Array(meters.channels.enumerated()), id: \.offset) { index, meter in
                        MeterCell(index: index, name: index < names.count ? names[index] : "", meter: meter,
                                  isLTC: index == ltcChannel, isMonitored: monitored.contains(index),
                                  onMonitor: { onMonitor(index) })
                    }
                }
                .padding(.bottom, 10)
            }
        }
    }
}

struct MeterCell: View {
    let index: Int
    let name: String
    let meter: ChannelMeter
    let isLTC: Bool
    let isMonitored: Bool
    let onMonitor: () -> Void

    private var levelText: String {
        meter.holdDB < Decibels.meterFloor ? "-∞" : String(format: "%.0f", meter.holdDB)
    }

    var body: some View {
        VStack(spacing: 5) {
            LED(on: meter.clip, color: Theme.red, size: 7)
            LEDMeter(peakDB: meter.peakDB, holdDB: meter.holdDB)
                .frame(width: 16)
                .frame(maxHeight: .infinity)
                .meterWindow()
            Text(levelText)
                .font(Theme.mono(9))
                .foregroundStyle(meter.present ? Theme.text : Theme.dim)
            Text("\(index + 1)")
                .font(Theme.label(12))
                .foregroundStyle(isLTC ? Theme.green : Theme.text)
            Button(Theme.legend("MON"), action: onMonitor)
                .buttonStyle(HWButtonStyle(lit: isMonitored, color: Theme.monitorKey, compact: true))
                .help("Listen to this input on the monitor output")
        }
        .frame(width: 44)
        .padding(.vertical, 6)
        .stripBackground()
        .help(isLTC ? "Input \(name) · LTC reader" : "Input \(name)")
    }
}

// MARK: Outputs

struct OutputsPanel: View {
    @EnvironmentObject private var audio: AudioEngine

    private let presets: [(label: String, value: Double)] = [("100", 100), ("440", 440), ("1k", 1000), ("10k", 10_000)]

    var body: some View {
        Panel("OUTPUTS", fillHeight: true) {
            VStack(alignment: .leading, spacing: 10) {
                generator
                Rectangle().fill(Theme.edge).frame(height: 1)
                HStack(spacing: 4) {
                    FieldLabel("ASSIGN")
                    Spacer()
                    Button(Theme.legend("◀ PREV")) { audio.step(-1) }
                        .buttonStyle(HWButtonStyle(compact: true))
                    Button(Theme.legend("NEXT ▶")) { audio.step(1) }
                        .buttonStyle(HWButtonStyle(compact: true))
                    Button(Theme.legend("ALL OFF")) { audio.allOff() }
                        .buttonStyle(HWButtonStyle(lit: audio.anythingAudible, color: Theme.red, compact: true))
                        .help("Silences every output and stops listening to inputs")
                }
                if audio.outputNames.isEmpty {
                    Text(Theme.legend(audio.isRunning ? "NO OUTPUT DEVICE" : "ENGINE OFF"))
                        .font(Theme.label(13))
                        .foregroundStyle(Theme.dim)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 6)], spacing: 6) {
                            ForEach(audio.outputNames.indices, id: \.self) { index in
                                OutputCell(index: index)
                            }
                        }
                    }
                }
            }
        }
    }

    private var generator: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 9) {
            GridRow {
                FieldLabel("SIGNAL")
                KeyGroup {
                    ForEach(Waveform.allCases) { waveform in
                        Button(Theme.legend(waveform.label)) { audio.waveform = waveform }
                            .buttonStyle(HWButtonStyle(lit: audio.waveform == waveform, compact: true))
                    }
                }
            }
            GridRow {
                FieldLabel("FREQ")
                HStack(spacing: 4) {
                    KeyGroup {
                        ForEach(presets, id: \.value) { preset in
                            Button(Theme.legend(preset.label)) { audio.frequency = preset.value }
                                .buttonStyle(HWButtonStyle(lit: audio.frequency == preset.value, compact: true))
                        }
                    }
                    Slider(value: Binding(get: { log10(audio.frequency) },
                                          set: { audio.frequency = pow(10, $0).rounded() }),
                           in: log10(20)...log10(20_000))
                        .tint(Theme.value(Theme.amber))
                    Text(audio.frequency >= 1000 ? String(format: "%.2f kHz", audio.frequency / 1000) : "\(Int(audio.frequency)) Hz")
                        .readout(Theme.amber, width: 80)
                }
                .disabled(audio.waveform != .sine)
                .opacity(audio.waveform == .sine ? 1 : 0.4)
            }
            GridRow {
                FieldLabel("LEVEL")
                HStack(spacing: 4) {
                    Slider(value: Binding(get: { audio.levelDB }, set: { audio.levelDB = ($0 * 2).rounded() / 2 }),
                           in: -60...0)
                        .tint(Theme.value(Theme.amber))
                    Text(String(format: "%.1f dBFS", audio.levelDB))
                        .readout(audio.levelDB > -6 ? Theme.red : Theme.amber, width: 90)
                }
            }
            GridRow {
                FieldLabel("MONITOR")
                    .help("Where inputs switched to MON are played, and how loud")
                HStack(spacing: 4) {
                    Picker("", selection: $audio.monitorOutput) {
                        ForEach(audio.monitorDestinations, id: \.first) { destination in
                            Text(destination.label).tag(destination.first)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 104)
                    .disabled(audio.outputNames.isEmpty)
                    Slider(value: Binding(get: { audio.monitorLevelDB }, set: { audio.monitorLevelDB = ($0 * 2).rounded() / 2 }),
                           in: -60...0)
                        .tint(Theme.value(Theme.amber))
                    Text(String(format: "%.1f dB", audio.monitorLevelDB))
                        .readout(audio.monitorLevelDB > -6 ? Theme.red : Theme.amber, width: 90)
                }
            }
        }
    }
}

struct OutputCell: View {
    @EnvironmentObject private var audio: AudioEngine
    let index: Int

    var body: some View {
        let source = audio.source(index)
        VStack(spacing: 5) {
            Text("\(index + 1)")
                .font(Theme.label(13))
                .foregroundStyle(source == .off ? Theme.dim : Theme.text)
            HStack(spacing: 3) {
                Button(Theme.legend("GEN")) { audio.toggle(index, .generator) }
                    .buttonStyle(HWButtonStyle(lit: source == .generator, color: Theme.generatorKey, compact: true))
                Button(Theme.legend("LTC")) { audio.toggle(index, .ltc) }
                    .buttonStyle(HWButtonStyle(lit: source == .ltc, color: Theme.ltcKey, compact: true))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .recessed()
        .help(index < audio.outputNames.count ? "Output \(audio.outputNames[index])" : "")
    }
}
