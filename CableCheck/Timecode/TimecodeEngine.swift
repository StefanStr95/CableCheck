import CableCheckCore
import CoreMIDI
import SwiftUI

struct TimecodeReading: Equatable {
    enum Status { case idle, running, still }

    var status = Status.idle
    var timecode: Timecode?
    var rate: FrameRate?
    var drop = false
    var measuredFPS: Double?
    var detail = ""
}

/// Timecode generator plus the LTC, MTC and Art-Net readers.
@MainActor
final class TimecodeEngine: ObservableObject {
    @Published private(set) var ltcIn = TimecodeReading()
    @Published private(set) var mtcIn = TimecodeReading()
    @Published private(set) var artIn = TimecodeReading()
    @Published private(set) var generatorTC = Timecode.zero
    @Published private(set) var running = false

    @Published var rate: FrameRate { didSet { rateChanged() } }
    @Published var startText: String { didSet { Defaults.set(startText, "tc.start") } }
    @Published var stillFrames: Bool { didSet { stillChanged() } }
    @Published var mtcOutEnabled: Bool { didSet { Defaults.set(mtcOutEnabled, "mtc.outEnabled"); refreshSender() } }
    @Published var mtcOutPort: MIDIUniqueID { didSet { Defaults.set(Int(mtcOutPort), "mtc.outPort"); refreshSender() } }
    @Published var mtcInPort: MIDIUniqueID { didSet { Defaults.set(Int(mtcInPort), "mtc.inPort"); receiver.setAcceptedSource(mtcInPort) } }
    /// Art-Net timecode goes onto the network, so it is always off after a start.
    @Published var artOutEnabled = false { didSet { artOutChanged() } }
    /// Empty sends to the broadcast address.
    @Published var artOutTarget: String

    private let log: LogStore
    private let activity: ActivityStore
    private let transport: TimecodeTransport
    private let audio: AudioEngine
    private let midi: MIDIEngine
    private let receiver: MTCReceiver
    private let sender: MTCSender
    private let artReceiver: ArtTimecodeReceiver
    private let artSender: ArtTimecodeSender
    /// The target that is in use. The text field may hold another one until Return is pressed.
    @Published private(set) var artAppliedTarget: String
    private var artLoggedRate: FrameRate?

    private var ltcWindow: [Double] = []
    private var ltcLastHost: UInt64 = 0
    private var ltcPrevious: Timecode?
    private var ltcRepeats = 0
    private var ltcLoggedRate: FrameRate?
    private var mtcLoggedRate: FrameRate?

    init(log: LogStore, activity: ActivityStore, transport: TimecodeTransport,
         audio: AudioEngine, midi: MIDIEngine, receiver: MTCReceiver,
         artReceiver: ArtTimecodeReceiver, artnet: UDPSocket, artnetPort: UInt16) {
        self.log = log
        self.activity = activity
        self.transport = transport
        self.audio = audio
        self.midi = midi
        self.receiver = receiver
        sender = MTCSender(transport: transport, activity: activity)
        self.artReceiver = artReceiver
        artSender = ArtTimecodeSender(transport: transport, activity: activity, socket: artnet, port: artnetPort)
        let artTarget = Defaults.string("artnet.tcTarget") ?? ""
        artOutTarget = artTarget
        artAppliedTarget = artTarget

        let rate = FrameRate(rawValue: Defaults.string("tc.rate") ?? "") ?? .fps25
        let start = Defaults.string("tc.start") ?? "01:00:00:00"
        let still = Defaults.bool("tc.still", default: false)
        self.rate = rate
        startText = start
        stillFrames = still
        mtcOutEnabled = Defaults.bool("mtc.outEnabled", default: false)
        mtcOutPort = MIDIUniqueID(truncatingIfNeeded: Defaults.int("mtc.outPort", default: 0))
        mtcInPort = MIDIUniqueID(truncatingIfNeeded: Defaults.int("mtc.inPort", default: 0))

        let position = Timecode(string: start) ?? .zero
        transport.mutate {
            $0.rate = rate
            $0.still = still
            $0.anchorFrame = position.frameNumber(rate: rate)
            $0.anchorHost = HostTime.now()
        }
        generatorTC = transport.snapshot().timecode(at: HostTime.now())
        receiver.setAcceptedSource(mtcInPort)
        refreshSender()
    }

    // MARK: Generator

    func run() {
        guard !running else { return }
        let now = HostTime.now()
        transport.mutate {
            $0.anchorHost = now
            $0.running = true
        }
        running = true
        logOutputs("Run from \(text(transport.snapshot().timecode(at: now)))  \(rate.label) fps")
    }

    func stop() {
        guard running else { return }
        let now = HostTime.now()
        transport.mutate {
            $0.anchorFrame = $0.frame(at: now) % $0.rate.framesPerDay
            $0.anchorHost = now
            $0.running = false
        }
        running = false
        logOutputs("Stop at \(text(transport.snapshot().timecode(at: now)))" + (stillFrames ? "  (still frames)" : ""))
    }

    /// Jumps to the start time, running or not.
    func locate() {
        let rate = self.rate
        let parsed = Timecode(string: startText) ?? .zero
        let position = Timecode(frameNumber: parsed.frameNumber(rate: rate), rate: rate)
        let now = HostTime.now()
        transport.mutate {
            $0.anchorFrame = position.frameNumber(rate: rate)
            $0.anchorHost = now
        }
        startText = position.string(drop: rate.isDrop)
        logOutputs("Locate \(text(position))")
    }

    private func rateChanged() {
        Defaults.set(rate.rawValue, "tc.rate")
        let rate = self.rate
        let now = HostTime.now()
        transport.mutate {
            var position = $0.timecode(at: now)
            position.frames = min(position.frames, rate.nominal - 1)
            $0.rate = rate
            $0.anchorFrame = Timecode(frameNumber: position.frameNumber(rate: rate), rate: rate).frameNumber(rate: rate)
            $0.anchorHost = now
        }
        logOutputs("Format \(rate.label) fps")
    }

    private func stillChanged() {
        Defaults.set(stillFrames, "tc.still")
        let still = stillFrames
        transport.mutate { $0.still = still }
    }

    private func text(_ timecode: Timecode) -> String {
        timecode.string(drop: rate.isDrop)
    }

    private var mtcOutName: String {
        midi.outputs.first { $0.id == mtcOutPort }?.name ?? ""
    }

    private var artOutName: String {
        artAppliedTarget.isEmpty ? "Broadcast" : artAppliedTarget
    }

    private func logOutputs(_ message: String) {
        let ltcChannel = audio.ltcOutputChannel
        if ltcChannel >= 0 { log.log(.ltc, .output, source: "OUT \(ltcChannel + 1)", message) }
        if mtcOutEnabled, !mtcOutName.isEmpty { log.log(.mtc, .output, source: mtcOutName, message) }
        if artOutEnabled { log.log(.atc, .output, source: artOutName, message) }
        if ltcChannel < 0, !(mtcOutEnabled && !mtcOutName.isEmpty), !artOutEnabled {
            log.log(.system, source: "Generator", message + "  (no output assigned)")
        }
    }

    private func artOutChanged() {
        artSender.configure(enabled: artOutEnabled, target: artAppliedTarget)
        log.log(.atc, .output, source: artOutName,
                artOutEnabled ? "Art-Net timecode on, \(rate.label) fps" : "Art-Net timecode off")
    }

    func applyArtTarget() {
        let target = artOutTarget.trimmingCharacters(in: .whitespaces)
        artOutTarget = target
        guard target != artAppliedTarget else { return }
        artAppliedTarget = target
        Defaults.set(target, "artnet.tcTarget")
        artSender.configure(enabled: artOutEnabled, target: target)
        if artOutEnabled { log.log(.atc, .output, source: artOutName, "Sending to \(artOutName)") }
    }

    /// Call when the MIDI port list or the MTC output settings changed.
    func refreshSender() {
        sender.configure(enabled: mtcOutEnabled, send: midi.rawSender(for: mtcOutPort))
    }

    // MARK: Display timer

    func tick() {
        let now = HostTime.now()
        let position = transport.snapshot().timecode(at: now)
        if position != generatorTC { generatorTC = position }
        if audio.isRunning, audio.ltcOutputChannel >= 0, running || stillFrames {
            activity.mark(.ltc, output: true)
        }
        tickLTC(now: now)
        tickMTC(now: now)
        tickArtNet(now: now)
    }

    private func tickLTC(now: UInt64) {
        var reading = ltcIn
        let source = "IN \(audio.ltcInputChannel + 1)"

        for decoded in audio.drainLTC() {
            let timecode = decoded.frame.timecode
            let drop = decoded.frame.dropFrame
            if decoded.samplesPerFrame > 0 {
                // A word whose length is off by more than 1 % means the format changed:
                // start measuring again instead of averaging two rates together.
                if ltcWindow.count >= 2, let first = ltcWindow.first, let last = ltcWindow.last {
                    let average = (last - first) / Double(ltcWindow.count - 1)
                    let length = decoded.endSample - last
                    if average > 0, abs(length - average) > average * 0.01 {
                        ltcWindow = []
                    }
                }
                ltcWindow.append(decoded.endSample)
                if ltcWindow.count > 60 { ltcWindow.removeFirst() }
            } else {
                ltcWindow = [decoded.endSample]
            }
            var measured: Double?
            if ltcWindow.count >= 3, let first = ltcWindow.first, let last = ltcWindow.last, last > first {
                measured = Double(ltcWindow.count - 1) * audio.inputRate / (last - first)
            }
            let rate = measured.flatMap { FrameRate.classify(measuredFPS: $0, drop: drop) }

            if reading.status == .idle {
                log.log(.ltc, .input, source: source, "Lock at \(timecode.string(drop: drop))")
                ltcRepeats = 0
            } else if let previous = ltcPrevious {
                if timecode == previous {
                    ltcRepeats += 1
                } else {
                    ltcRepeats = 0
                    if let rate, previous.adding(1, rate: rate) != timecode {
                        log.log(.ltc, .input, source: source,
                                "Jump \(previous.string(drop: drop)) → \(timecode.string(drop: drop))")
                    }
                }
            }
            let status: TimecodeReading.Status = ltcRepeats >= 2 ? .still : .running
            if reading.status != .idle, status != reading.status {
                log.log(.ltc, .input, source: source,
                        status == .still ? "Still at \(timecode.string(drop: drop))" : "Running from \(timecode.string(drop: drop))")
            }
            // Wait for a third of a second of words before trusting the measured format.
            if let rate, ltcWindow.count >= 10, rate != ltcLoggedRate {
                ltcLoggedRate = rate
                log.log(.ltc, .input, source: source, "Format \(rate.label) fps")
            }

            reading.status = status
            reading.timecode = timecode
            reading.drop = drop
            reading.rate = rate
            reading.measuredFPS = measured
            reading.detail = "UB \(decoded.frame.userBitsString)"
            ltcPrevious = timecode
            ltcLastHost = now
            activity.mark(.ltc, output: false)
        }

        if reading.status != .idle, HostTime.elapsed(from: ltcLastHost, to: now) > 0.25 {
            log.log(.ltc, .input, source: source, "Lost at \(reading.timecode?.string(drop: reading.drop) ?? "?")")
            reading.status = .idle
            reading.measuredFPS = nil
            ltcWindow = []
            ltcPrevious = nil
            ltcRepeats = 0
            ltcLoggedRate = nil
        }
        if reading != ltcIn { ltcIn = reading }
    }

    private func tickMTC(now: UInt64) {
        let snapshot = receiver.snapshot()
        for full in snapshot.fullFrames {
            let rate = FrameRate.fromMTC(rateCode: full.rateCode)
            log.log(.mtc, .input, source: full.source,
                    "Full frame \(full.timecode.string(drop: rate.isDrop))  \(rate.label) fps")
        }

        var reading = mtcIn
        let status: TimecodeReading.Status
        if snapshot.lastQuarterFrame != 0, HostTime.elapsed(from: snapshot.lastQuarterFrame, to: now) < 0.15 {
            status = .running
        } else if snapshot.lastFullFrame != 0, HostTime.elapsed(from: snapshot.lastFullFrame, to: now) < 1 {
            status = .still
        } else {
            status = .idle
        }

        // MTC cannot flag pulled-down rates, so the measured speed decides.
        var rate = FrameRate.fromMTC(rateCode: snapshot.rateCode)
        if status == .running, let measured = snapshot.measuredFPS, snapshot.measuredSpan > 2 {
            if rate == .fps24, abs(measured - FrameRate.fps23976.real) < 0.012 { rate = .fps23976 }
            if rate == .fps30, abs(measured - FrameRate.fps2997.real) < 0.015 { rate = .fps2997 }
        } else if status == .running, let previous = reading.rate, previous.mtcRateCode == snapshot.rateCode {
            rate = previous
        }

        let timecodeText = snapshot.timecode?.string(drop: rate.isDrop) ?? "?"
        if status != reading.status {
            switch status {
            case .running:
                log.log(.mtc, .input, source: snapshot.source, "Running from \(timecodeText)")
                mtcLoggedRate = nil
            case .idle where reading.status == .running:
                log.log(.mtc, .input, source: snapshot.source, "Stopped at \(timecodeText)")
            default:
                break
            }
        }
        if status == .running, snapshot.timecode != nil, rate != mtcLoggedRate,
           snapshot.measuredSpan > 2 || mtcLoggedRate == nil {
            mtcLoggedRate = rate
            log.log(.mtc, .input, source: snapshot.source, "Format \(rate.label) fps")
        }
        if status != .idle { activity.mark(.mtc, output: false) }

        reading.status = status
        reading.timecode = snapshot.timecode
        reading.rate = snapshot.timecode == nil ? nil : rate
        reading.drop = rate.isDrop
        reading.measuredFPS = status == .running ? snapshot.measuredFPS : nil
        reading.detail = snapshot.source
        if reading != mtcIn { mtcIn = reading }
    }

    private func tickArtNet(now: UInt64) {
        let snapshot = artReceiver.snapshot()
        var reading = artIn
        let age = HostTime.elapsed(from: snapshot.lastHost, to: now)
        let status: TimecodeReading.Status
        if snapshot.lastHost == 0 || age > 1 {
            status = .idle
        } else if snapshot.repeats >= 2 || age > 0.15 {
            // The same frame again and again, or one last frame after a stop.
            status = .still
        } else {
            status = .running
        }

        // Like MTC, Art-Net has four rate types only, so the measured speed tells 23.976 from 24.
        var rate = FrameRate.fromMTC(rateCode: snapshot.rateCode)
        if status == .running, let measured = snapshot.measuredFPS, snapshot.measuredSpan > 2 {
            if rate == .fps24, abs(measured - FrameRate.fps23976.real) < 0.012 { rate = .fps23976 }
            if rate == .fps30, abs(measured - FrameRate.fps2997.real) < 0.015 { rate = .fps2997 }
        } else if status != .idle, let previous = reading.rate, previous.mtcRateCode == snapshot.rateCode {
            rate = previous
        }

        let timecodeText = snapshot.timecode?.string(drop: rate.isDrop) ?? "?"
        if status != reading.status {
            switch status {
            case .running:
                log.log(.atc, .input, source: snapshot.source, "Running from \(timecodeText)")
                artLoggedRate = nil
            case .still:
                log.log(.atc, .input, source: snapshot.source, "Still at \(timecodeText)")
            case .idle:
                log.log(.atc, .input, source: snapshot.source, "Lost at \(timecodeText)")
            }
        }
        if status == .running, rate != artLoggedRate, snapshot.measuredSpan > 2 || artLoggedRate == nil {
            artLoggedRate = rate
            log.log(.atc, .input, source: snapshot.source, "Format \(rate.label) fps")
        }

        reading.status = status
        reading.timecode = snapshot.timecode
        reading.rate = snapshot.timecode == nil ? nil : rate
        reading.drop = rate.isDrop
        reading.measuredFPS = status == .running ? snapshot.measuredFPS : nil
        reading.detail = snapshot.source
        if reading != artIn { artIn = reading }
    }
}
