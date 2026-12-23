import CableCheckCore
import Foundation

/// Position of the timecode generator. Readable from the audio and MIDI threads.
final class TimecodeTransport {
    struct State {
        var running = false
        var rate = FrameRate.fps25
        /// Frame number at `anchorHost`.
        var anchorFrame = 0
        var anchorHost: UInt64 = 0
        /// Keep sending the current frame while stopped.
        var still = false
        /// Changes on every start, stop, locate or format change.
        var generation: UInt64 = 0

        func frame(at host: UInt64) -> Int {
            guard running else { return anchorFrame }
            return anchorFrame + Int(HostTime.elapsed(from: anchorHost, to: host) * rate.real)
        }

        func timecode(at host: UInt64) -> Timecode {
            Timecode(frameNumber: frame(at: host), rate: rate)
        }
    }

    private var state = State()
    private let lock = UnfairLock()

    func snapshot() -> State {
        lock.withLock { state }
    }

    func mutate(_ change: (inout State) -> Void) {
        lock.withLock {
            change(&state)
            state.generation += 1
        }
    }
}

/// Hands LTC words to the encoder. Lives on the audio output thread.
/// The words follow the audio clock and are re-aligned to the transport
/// whenever it jumps or the two clocks have drifted two frames apart.
final class LTCFeed {
    private let transport: TimecodeTransport
    private var generation = UInt64.max
    private var frameNumber = 0

    init(transport: TimecodeTransport) {
        self.transport = transport
    }

    func next(host: UInt64) -> (frame: LTCFrame, rate: FrameRate)? {
        let state = transport.snapshot()
        if !state.running {
            generation = UInt64.max
            guard state.still else { return nil }
            frameNumber = state.anchorFrame
        } else {
            let expected = state.frame(at: host)
            if state.generation != generation || abs(expected - (frameNumber + 1)) >= 2 {
                frameNumber = expected
                generation = state.generation
            } else {
                frameNumber += 1
            }
        }
        let timecode = Timecode(frameNumber: frameNumber, rate: state.rate)
        return (LTCFrame(timecode: timecode, dropFrame: state.rate.isDrop), state.rate)
    }
}
