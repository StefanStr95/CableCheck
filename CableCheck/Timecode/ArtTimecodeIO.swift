import CableCheckCore
import Foundation

/// Receives Art-Net timecode on the network queue and keeps the latest state for the UI.
final class ArtTimecodeReceiver {
    struct Snapshot {
        var timecode: Timecode?
        var rateCode: UInt8 = 1
        var lastHost: UInt64 = 0
        /// How many packets in a row carried the same time.
        var repeats = 0
        var measuredFPS: Double?
        /// Seconds of running timecode the measurement covers.
        var measuredSpan: Double = 0
        var source = ""
    }

    private let lock = UnfairLock()
    private var state = Snapshot()
    private var times: [UInt64] = []
    private let activity: ActivityStore

    init(activity: ActivityStore) {
        self.activity = activity
    }

    func received(_ timecode: Timecode, rateCode: UInt8, host: UInt64, sender: String) {
        activity.mark(.atc, output: false)
        lock.withLock {
            let gap = HostTime.elapsed(from: state.lastHost, to: host)
            if timecode == state.timecode, gap < 0.5 {
                state.repeats += 1
            } else {
                state.repeats = 0
            }
            // The speed is measured over frames that advance, one packet per frame.
            if state.repeats > 0 || gap > 0.25 {
                times.removeAll(keepingCapacity: true)
                state.measuredFPS = nil
                state.measuredSpan = 0
            }
            times.append(host)
            if times.count > 121 { times.removeFirst() }
            if times.count >= 9, let first = times.first, host > first {
                let span = HostTime.seconds(host - first)
                state.measuredFPS = Double(times.count - 1) / span
                state.measuredSpan = span
            }
            state.timecode = timecode
            state.rateCode = rateCode
            state.lastHost = host
            state.source = sender
        }
    }

    func snapshot() -> Snapshot {
        lock.withLock { state }
    }
}

/// Sends Art-Net timecode from the transport on its own high-priority thread, one packet per frame.
final class ArtTimecodeSender {
    private let transport: TimecodeTransport
    private let activity: ActivityStore
    private let socket: UDPSocket
    private let port: UInt16
    private let lock = UnfairLock()
    private var enabled = false
    /// Empty sends to the broadcast address.
    private var target = ""

    init(transport: TimecodeTransport, activity: ActivityStore, socket: UDPSocket, port: UInt16) {
        self.transport = transport
        self.activity = activity
        self.socket = socket
        self.port = port
        let thread = Thread { [weak self] in self?.run() }
        thread.name = "CableCheck Art-Net timecode"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func configure(enabled: Bool, target: String) {
        lock.withLock {
            self.enabled = enabled
            self.target = target
        }
    }

    private func send(_ timecode: Timecode, rate: FrameRate, to target: String) {
        let packet = ArtNet.timecode(timecode, rateCode: rate.mtcRateCode)
        if target.isEmpty {
            socket.sendBroadcast(packet, port: port)
        } else {
            socket.send(packet, host: target, port: port)
        }
        activity.mark(.atc, output: true)
    }

    private func run() {
        ThreadPriority.makeCurrentThreadTimeCritical()
        var generation = UInt64.max
        var locatedGeneration = UInt64.max
        var frame = 0
        var lastStill: UInt64 = 0

        while true {
            let (enabled, target): (Bool, String) = lock.withLock { (self.enabled, self.target) }
            guard enabled else {
                generation = UInt64.max
                locatedGeneration = UInt64.max
                usleep(20_000)
                continue
            }
            let state = transport.snapshot()
            let now = HostTime.now()

            if !state.running {
                generation = UInt64.max
                if state.generation != locatedGeneration {
                    // Stopped or located: tell receivers where we are.
                    locatedGeneration = state.generation
                    send(state.timecode(at: now), rate: state.rate, to: target)
                    lastStill = now
                } else if state.still, HostTime.elapsed(from: lastStill, to: now) >= 1 / state.rate.real {
                    send(state.timecode(at: now), rate: state.rate, to: target)
                    lastStill = now
                }
                usleep(4_000)
                continue
            }

            if state.generation != generation {
                generation = state.generation
                locatedGeneration = state.generation
                // Start on the next frame boundary.
                frame = Int((HostTime.elapsed(from: state.anchorHost, to: now) * state.rate.real).rounded(.up))
            }
            mach_wait_until(state.anchorHost + HostTime.ticks(seconds: Double(frame) / state.rate.real))
            guard transport.snapshot().generation == generation else { continue }
            send(Timecode(frameNumber: state.anchorFrame + frame, rate: state.rate), rate: state.rate, to: target)
            frame += 1
        }
    }
}
