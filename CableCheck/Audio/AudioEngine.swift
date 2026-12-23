import AVFoundation
import CableCheckCore
import CoreAudio
import SwiftUI

struct ChannelMeter: Equatable {
    var peakDB: Float = Decibels.silence
    var rmsDB: Float = Decibels.silence
    var holdDB: Float = Decibels.silence
    var holdAge: Double = 0
    var clip = false
    var present = false
    var silence: Double = 0
}

/// Meter values for the UI, republished at display rate.
final class MeterStore: ObservableObject {
    @Published var channels: [ChannelMeter] = []

    func resetPeaks() {
        for index in channels.indices {
            channels[index].holdDB = channels[index].peakDB
            channels[index].clip = false
        }
    }
}

@MainActor
final class AudioEngine: ObservableObject {
    static let noDevice = "none"

    enum MicAccess { case unknown, granted, denied }

    @Published private(set) var devices: [AudioDeviceInfo] = []
    @Published private(set) var inputUID: String
    @Published private(set) var outputUID: String
    @Published private(set) var isRunning = false
    @Published private(set) var inputRate: Double = 0
    @Published private(set) var outputRate: Double = 0
    @Published private(set) var inputNames: [String] = []
    @Published private(set) var outputNames: [String] = []
    @Published private(set) var routing: [ChannelSource] = []
    @Published private(set) var micAccess = MicAccess.unknown
    @Published private(set) var errorText: String?

    @Published var waveform: Waveform { didSet { Defaults.set(waveform.rawValue, "gen.waveform"); pushParams() } }
    @Published var frequency: Double { didSet { Defaults.set(frequency, "gen.frequency"); pushParams() } }
    @Published var levelDB: Double { didSet { Defaults.set(levelDB, "gen.level"); pushParams() } }
    @Published var ltcLevelDB: Double { didSet { Defaults.set(ltcLevelDB, "ltc.level"); pushParams() } }
    /// Zero-based input channel the LTC reader listens to, -1 for none.
    @Published var ltcInputChannel: Int { didSet { Defaults.set(ltcInputChannel, "ltc.inputChannel"); pushParams() } }
    /// Input channels being listened to. Never saved, so nothing is audible after a restart.
    @Published private(set) var monitored: Set<Int> = []
    @Published var monitorLevelDB: Double { didSet { Defaults.set(monitorLevelDB, "mon.level"); pushParams() } }
    /// First output channel that plays the monitored inputs.
    @Published var monitorOutput: Int { didSet { Defaults.set(monitorOutput, "mon.output"); pushParams() } }

    let meters = MeterStore()

    private let log: LogStore
    private let activity: ActivityStore
    private let transport: TimecodeTransport
    private var core: AudioRenderCore?
    private var ios: [AudioDeviceIO] = []
    private var listeners: [HALListener] = []
    private var deviceListListener: HALListener?
    private var wantsRunning = false
    private var restartScheduled = false
    private var peakScratch: [Float] = []
    private var rmsScratch: [Float] = []
    private var lastClipLog: [Int: Date] = [:]

    init(log: LogStore, activity: ActivityStore, transport: TimecodeTransport) {
        self.log = log
        self.activity = activity
        self.transport = transport
        waveform = Waveform(rawValue: Defaults.string("gen.waveform") ?? "") ?? .sine
        frequency = Defaults.double("gen.frequency", default: 1000)
        levelDB = Defaults.double("gen.level", default: -20)
        ltcLevelDB = Defaults.double("ltc.level", default: -12)
        ltcInputChannel = Defaults.int("ltc.inputChannel", default: 0)
        monitorLevelDB = Defaults.double("mon.level", default: -20)
        monitorOutput = Defaults.int("mon.output", default: 0)

        let all = HAL.allDevices()
        func initial(_ key: String, input: Bool) -> String {
            if let saved = Defaults.string(key) { return saved }
            let fallback = HAL.defaultDevice(input: input)
            return all.first { $0.id == fallback }?.uid ?? AudioEngine.noDevice
        }
        inputUID = initial("audio.inputUID", input: true)
        outputUID = initial("audio.outputUID", input: false)
        devices = all

        deviceListListener = HALListener(object: AudioObjectID(kAudioObjectSystemObject),
                                         selector: kAudioHardwarePropertyDevices) { [weak self] in
            Task { @MainActor in self?.deviceListChanged() }
        }
    }

    // MARK: Devices

    var inputDevices: [AudioDeviceInfo] { devices.filter { $0.inputChannels > 0 } }
    var outputDevices: [AudioDeviceInfo] { devices.filter { $0.outputChannels > 0 } }

    func selectInput(_ uid: String) {
        guard uid != inputUID else { return }
        inputUID = uid
        Defaults.set(uid, "audio.inputUID")
        if wantsRunning { start() }
    }

    func selectOutput(_ uid: String) {
        guard uid != outputUID else { return }
        outputUID = uid
        Defaults.set(uid, "audio.outputUID")
        if wantsRunning { start() }
    }

    private func deviceListChanged() {
        let before = Set(devices.map(\.uid))
        devices = HAL.allDevices()
        let after = Set(devices.map(\.uid))
        for device in devices where !before.contains(device.uid) {
            log.log(.audio, source: device.name, "Device connected")
        }
        guard before != after else { return }
        let activeMissing = ios.contains { io in !devices.contains { $0.id == io.deviceID } }
        if activeMissing {
            log.log(.audio, "Active device disconnected")
            stopIO()
            errorText = "Device disconnected"
        } else if wantsRunning && !isRunning {
            start()
        }
    }

    private func scheduleRestart() {
        guard !restartScheduled else { return }
        restartScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            self.restartScheduled = false
            if self.wantsRunning {
                self.log.log(.audio, "Device format changed, restarting")
                self.start()
            }
        }
    }

    // MARK: Start / stop

    func toggle() {
        if isRunning { stop() } else { start() }
    }

    func stop() {
        wantsRunning = false
        if isRunning { log.log(.audio, "Engine stopped") }
        stopIO()
    }

    private func stopIO() {
        ios.forEach { $0.stop() }
        ios = []
        listeners = []
        core = nil
        isRunning = false
        meters.channels = []
    }

    func start() {
        stopIO()
        wantsRunning = true
        errorText = nil
        devices = HAL.allDevices()
        let input = devices.first { $0.uid == inputUID && $0.inputChannels > 0 }
        let output = devices.first { $0.uid == outputUID && $0.outputChannels > 0 }
        guard input != nil || output != nil else {
            inputNames = []
            outputNames = []
            routing = []
            errorText = "No audio device selected"
            return
        }

        if input != nil {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.wantsRunning else { return }
                        self.start()
                    }
                }
                return
            case .authorized:
                micAccess = .granted
            default:
                micAccess = .denied
                log.log(.audio, "No microphone permission: inputs will stay silent")
            }
        }

        let inCount = input?.inputChannels ?? 0
        let outCount = output?.outputChannels ?? 0
        let core = AudioRenderCore(inChannels: inCount, outChannels: outCount,
                                   inRate: input?.sampleRate ?? 0, outRate: output?.sampleRate ?? 0,
                                   sharedDevice: input != nil && input?.id == output?.id)
        let feed = LTCFeed(transport: transport)
        core.ltcProvider = { feed.next(host: $0) }
        self.core = core

        inputRate = input?.sampleRate ?? 0
        outputRate = output?.sampleRate ?? 0
        inputNames = input.map { HAL.channelNames($0.id, scope: kAudioObjectPropertyScopeInput, count: inCount) } ?? []
        outputNames = output.map { HAL.channelNames($0.id, scope: kAudioObjectPropertyScopeOutput, count: outCount) } ?? []
        // Outputs always come up muted.
        routing = [ChannelSource](repeating: .off, count: outCount)
        monitored = []
        if inCount > 0, ltcInputChannel >= inCount { ltcInputChannel = 0 }
        if outCount > 0, monitorOutput >= outCount || monitorOutput < 0 { monitorOutput = 0 }
        meters.channels = [ChannelMeter](repeating: ChannelMeter(), count: inCount)
        peakScratch = [Float](repeating: 0, count: inCount)
        rmsScratch = [Float](repeating: 0, count: inCount)
        lastClipLog = [:]
        pushParams()

        do {
            if let input, let output, input.id == output.id {
                ios = [try AudioDeviceIO(deviceID: input.id, input: true, output: true, core: core)]
            } else {
                if let input { ios.append(try AudioDeviceIO(deviceID: input.id, input: true, output: false, core: core)) }
                if let output { ios.append(try AudioDeviceIO(deviceID: output.id, input: false, output: true, core: core)) }
            }
        } catch {
            stopIO()
            errorText = error.localizedDescription
            log.log(.audio, "Start failed: \(error.localizedDescription)")
            return
        }

        for id in Set([input?.id, output?.id].compactMap { $0 }) {
            for selector in [kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyStreamConfiguration] {
                listeners.append(HALListener(object: id, selector: selector) { [weak self] in
                    Task { @MainActor in self?.scheduleRestart() }
                })
            }
        }

        isRunning = true
        if let input {
            log.log(.audio, .input, source: input.name, "\(inCount) inputs at \(AudioEngine.rateText(input.sampleRate))")
        }
        if let output {
            log.log(.audio, .output, source: output.name, "\(outCount) outputs at \(AudioEngine.rateText(output.sampleRate))")
        }
    }

    static func rateText(_ rate: Double) -> String {
        rate.truncatingRemainder(dividingBy: 1000) == 0 ? "\(Int(rate / 1000)) kHz" : String(format: "%.1f kHz", rate / 1000)
    }

    // MARK: Output routing

    func source(_ channel: Int) -> ChannelSource {
        channel < routing.count ? routing[channel] : .off
    }

    /// Switches a channel to `source`, or off when it already plays that source.
    func toggle(_ channel: Int, _ source: ChannelSource) {
        guard routing.indices.contains(channel) else { return }
        let next: ChannelSource = routing[channel] == source ? .off : source
        routing[channel] = next
        logRouting(channel, next)
        pushParams()
    }

    func set(_ channel: Int, _ source: ChannelSource) {
        guard routing.indices.contains(channel), routing[channel] != source else { return }
        routing[channel] = source
        logRouting(channel, source)
        pushParams()
    }

    /// True while a generator, LTC or a monitored input is playing.
    var anythingAudible: Bool {
        !monitored.isEmpty || routing.contains { $0 != .off }
    }

    func allOff() {
        guard anythingAudible else { return }
        routing = [ChannelSource](repeating: .off, count: routing.count)
        monitored = []
        log.log(.audio, .output, source: "All outputs", "Off")
        pushParams()
    }

    // MARK: Input monitoring

    /// Output pairs the monitored inputs can play on.
    var monitorDestinations: [(first: Int, label: String)] {
        stride(from: 0, to: routing.count, by: 2).map { first in
            (first, first + 1 < routing.count ? "Out \(first + 1)+\(first + 2)" : "Out \(first + 1)")
        }
    }

    private var monitorOutCount: Int {
        max(0, min(2, routing.count - monitorOutput))
    }

    /// Starts or stops listening to an input. Several inputs are mixed together.
    func toggleMonitor(_ channel: Int) {
        guard meters.channels.indices.contains(channel) else { return }
        if monitored.contains(channel) {
            monitored.remove(channel)
            log.log(.audio, source: "IN \(channel + 1)", "Listening off")
        } else {
            guard let destination = monitorDestinations.first(where: { $0.first == monitorOutput }) else {
                log.log(.audio, source: "IN \(channel + 1)", "No output to listen on")
                return
            }
            monitored.insert(channel)
            log.log(.audio, source: "IN \(channel + 1)",
                    "Listening on \(destination.label) at \(String(format: "%.1f", monitorLevelDB)) dB")
        }
        pushParams()
    }

    /// Moves the generator to the next or previous output, for walking through a line check.
    func step(_ delta: Int) {
        guard !routing.isEmpty else { return }
        let current = routing.firstIndex(of: .generator)
        let next = current.map { ($0 + delta + routing.count) % routing.count } ?? (delta > 0 ? 0 : routing.count - 1)
        for index in routing.indices where routing[index] == .generator { routing[index] = .off }
        routing[next] = .generator
        logRouting(next, .generator)
        pushParams()
    }

    /// First output that carries LTC, -1 when none does.
    var ltcOutputChannel: Int {
        routing.firstIndex(of: .ltc) ?? -1
    }

    func setLTCOutputChannel(_ channel: Int) {
        for index in routing.indices where routing[index] == .ltc { routing[index] = .off }
        if routing.indices.contains(channel) {
            routing[channel] = .ltc
            logRouting(channel, .ltc)
        }
        pushParams()
    }

    private func logRouting(_ channel: Int, _ source: ChannelSource) {
        let text: String
        switch source {
        case .off: text = "Off"
        case .generator: text = "\(waveform.label) \(waveform == .sine ? "\(Int(frequency)) Hz " : "")at \(String(format: "%.1f", levelDB)) dBFS"
        case .ltc: text = "LTC at \(String(format: "%.1f", ltcLevelDB)) dBFS"
        }
        log.log(.audio, .output, source: "OUT \(channel + 1)", text)
    }

    private func pushParams() {
        core?.setParams(AudioRenderParams(routing: routing.map(\.rawValue),
                                          waveform: waveform,
                                          frequency: frequency,
                                          generatorGain: Float(Decibels.toLinear(levelDB)),
                                          ltcGain: Float(Decibels.toLinear(ltcLevelDB)),
                                          ltcInputChannel: ltcInputChannel,
                                          monitorInputs: monitored.sorted(),
                                          monitorOutFirst: monitorOutput,
                                          monitorOutCount: monitorOutCount,
                                          monitorGain: Float(Decibels.toLinear(monitorLevelDB))))
    }

    // MARK: Display timer

    func drainLTC() -> [LTCDecodedFrame] {
        core?.ltcQueue.drain() ?? []
    }

    func tick(interval: Double) {
        guard let core, isRunning else { return }
        if anythingAudible { activity.mark(.audio, output: true) }
        guard core.inChannels > 0 else { return }
        if !core.readMeters(peak: &peakScratch, rms: &rmsScratch) {
            for index in peakScratch.indices {
                peakScratch[index] = 0
                rmsScratch[index] = 0
            }
        }

        var channels = meters.channels
        var anyPresent = false
        for index in channels.indices {
            var meter = channels[index]
            // Any sample that is not zero counts: a faint signal still proves the path works.
            let peak = Decibels.meter(peakScratch[index])
            meter.peakDB = max(peak, meter.peakDB - Float(40 * interval))
            meter.rmsDB = Decibels.meter(rmsScratch[index])
            if peak >= meter.holdDB {
                meter.holdDB = peak
                meter.holdAge = 0
            } else {
                meter.holdAge += interval
                if meter.holdAge > 1.5 { meter.holdDB = max(meter.peakDB, meter.holdDB - Float(30 * interval)) }
            }
            if peakScratch[index] >= 0.999 {
                meter.clip = true
                let now = Date()
                if now.timeIntervalSince(lastClipLog[index] ?? .distantPast) > 2 {
                    lastClipLog[index] = now
                    log.log(.audio, .input, source: "IN \(index + 1)", "CLIP")
                }
            }
            if peak >= Decibels.meterFloor {
                if !meter.present {
                    meter.present = true
                    log.log(.audio, .input, source: "IN \(index + 1)", "Signal present, \(String(format: "%.1f", peak)) dBFS")
                }
                meter.silence = 0
            } else if meter.present {
                meter.silence += interval
                if meter.silence > 2 {
                    meter.present = false
                    log.log(.audio, .input, source: "IN \(index + 1)", "Signal lost")
                }
            }
            if meter.present { anyPresent = true }
            channels[index] = meter
        }
        if anyPresent { activity.mark(.audio, output: false) }
        if channels != meters.channels { meters.channels = channels }
    }
}
