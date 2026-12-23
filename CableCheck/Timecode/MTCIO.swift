import CableCheckCore
import CoreMIDI
import Foundation

/// Receives MTC on the MIDI thread and keeps the latest state for the UI.
final class MTCReceiver {
    struct Snapshot {
        var timecode: Timecode?
        var rateCode: UInt8 = 1
        var lastQuarterFrame: UInt64 = 0
        var lastFullFrame: UInt64 = 0
        var measuredFPS: Double?
        /// Seconds of quarter frames the measurement covers.
        var measuredSpan: Double = 0
        var source = ""
        /// Full-frame messages since the last snapshot, for the log.
        var fullFrames: [(timecode: Timecode, rateCode: UInt8, source: String)] = []
    }

    private let lock = UnfairLock()
    private var decoder = MTCDecoder()
    private var state = Snapshot()
    private var times: [UInt64] = []
    /// 0 accepts MTC from every input.
    private var acceptedSource: MIDIUniqueID = 0

    func setAcceptedSource(_ id: MIDIUniqueID) {
        lock.withLock {
            acceptedSource = id
            decoder.reset()
            times.removeAll()
            state = Snapshot()
        }
    }

    func quarterFrame(_ data: UInt8, host: UInt64, source: MIDIUniqueID, name: String) {
        lock.withLock {
            guard acceptedSource == 0 || acceptedSource == source else { return }
            if HostTime.elapsed(from: state.lastQuarterFrame, to: host) > 0.1 {
                times.removeAll(keepingCapacity: true)
                state.measuredFPS = nil
                state.measuredSpan = 0
            }
            // About four seconds of history, so MIDI jitter averages out.
            times.append(host)
            if times.count > 481 { times.removeFirst() }
            if times.count >= 33, let first = times.first, host > first {
                let span = HostTime.seconds(host - first)
                state.measuredFPS = Double(times.count - 1) / span / 4
                state.measuredSpan = span
            }
            state.lastQuarterFrame = host
            state.source = name
            if let result = decoder.quarterFrame(data) {
                state.timecode = result.timecode
                state.rateCode = result.rateCode
            }
        }
    }

    func fullFrame(_ timecode: Timecode, rateCode: UInt8, host: UInt64, source: MIDIUniqueID, name: String) {
        lock.withLock {
            guard acceptedSource == 0 || acceptedSource == source else { return }
            decoder.reset()
            state.timecode = timecode
            state.rateCode = rateCode
            state.lastFullFrame = host
            state.source = name
            if state.fullFrames.count < 64 { state.fullFrames.append((timecode, rateCode, name)) }
        }
    }

    func snapshot() -> Snapshot {
        lock.withLock {
            let copy = state
            state.fullFrames.removeAll()
            return copy
        }
    }
}

/// Sends MTC from the transport on its own high-priority thread.
final class MTCSender {
    private let transport: TimecodeTransport
    private let activity: ActivityStore
    private let lock = UnfairLock()
    private var enabled = false
    private var send: (([UInt8]) -> Void)?

    init(transport: TimecodeTransport, activity: ActivityStore) {
        self.transport = transport
        self.activity = activity
        let thread = Thread { [weak self] in self?.run() }
        thread.name = "CableCheck MTC"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func configure(enabled: Bool, send: (([UInt8]) -> Void)?) {
        lock.withLock {
            self.enabled = enabled
            self.send = send
        }
    }

    private func run() {
        ThreadPriority.makeCurrentThreadTimeCritical()
        var generation = UInt64.max
        var locatedGeneration = UInt64.max
        var quarter = 0
        var firstQuarter = 0
        var latched = Timecode.zero
        var lastStill: UInt64 = 0

        while true {
            let (enabled, send): (Bool, (([UInt8]) -> Void)?) = lock.withLock { (self.enabled, self.send) }
            guard enabled, let send else {
                generation = UInt64.max
                locatedGeneration = UInt64.max
                usleep(20_000)
                continue
            }
            let state = transport.snapshot()
            let now = HostTime.now()

            if !state.running {
                generation = UInt64.max
                let frame = MTC.fullFrameMessage(timecode: state.timecode(at: now), rateCode: state.rate.mtcRateCode)
                if state.generation != locatedGeneration {
                    // Stopped or located: tell receivers where we are.
                    locatedGeneration = state.generation
                    send(frame)
                    lastStill = now
                    activity.mark(.mtc, output: true)
                } else if state.still, HostTime.elapsed(from: lastStill, to: now) >= 1 / state.rate.real {
                    send(frame)
                    lastStill = now
                    activity.mark(.mtc, output: true)
                }
                usleep(4_000)
                continue
            }

            if state.generation != generation {
                generation = state.generation
                locatedGeneration = state.generation
                // Start the eight-piece cycle on the next frame boundary.
                let elapsed = HostTime.elapsed(from: state.anchorHost, to: now)
                quarter = Int((elapsed * state.rate.real).rounded(.up)) * 4
                firstQuarter = quarter
            }

            let due = state.anchorHost + HostTime.ticks(seconds: Double(quarter) / (state.rate.real * 4))
            mach_wait_until(due)
            guard transport.snapshot().generation == generation else { continue }

            let piece = (quarter - firstQuarter) & 7
            if piece == 0 {
                latched = Timecode(frameNumber: state.anchorFrame + quarter / 4, rate: state.rate)
            }
            send([0xF1, MTC.quarterFrameData(piece: piece, timecode: latched, rateCode: state.rate.mtcRateCode)])
            if piece == 0 { activity.mark(.mtc, output: true) }
            quarter += 1
        }
    }
}
