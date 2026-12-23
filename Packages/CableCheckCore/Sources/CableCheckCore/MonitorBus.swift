import Foundation
import os

/// Carries the monitored input signal, as one mono stream, from the input thread to the
/// output thread. The two sides may run on different devices: a cushion of buffered
/// audio absorbs their timing differences, and the reader resamples when the sample
/// rates differ. Nothing here allocates after `init`.
public final class MonitorBus {
    private let capacity: Int
    private let storage: UnsafeMutablePointer<Float>
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var readIndex = 0
    private var fill = 0
    private var phase: Double = 0
    private var primed = false

    /// Input frames consumed per output frame.
    public let ratio: Double
    /// Frames kept in reserve before playback starts.
    public let cushion: Int

    public init(inRate: Double, outRate: Double, cushion: Int) {
        let rate = inRate > 0 ? inRate : 48_000
        ratio = outRate > 0 ? rate / outRate : 1
        self.cushion = max(0, cushion)
        capacity = Int(rate) + 32_768
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        storage.deallocate()
        lock.deallocate()
    }

    /// Drops everything buffered. The reader waits for the cushion to fill again.
    public func reset() {
        os_unfair_lock_lock(lock)
        readIndex = 0
        fill = 0
        phase = 0
        primed = false
        os_unfair_lock_unlock(lock)
    }

    /// Input thread: appends `count` samples. When full, the oldest audio is dropped.
    public func write(_ samples: UnsafePointer<Float>, count: Int) {
        guard count > 0 else { return }
        var source = samples
        var count = count
        if count > capacity {
            source += count - capacity
            count = capacity
        }
        os_unfair_lock_lock(lock)
        let overflow = fill + count - capacity
        if overflow > 0 {
            readIndex = (readIndex + overflow) % capacity
            fill -= overflow
        }
        let writeIndex = (readIndex + fill) % capacity
        let first = min(count, capacity - writeIndex)
        (storage + writeIndex).update(from: source, count: first)
        if first < count { storage.update(from: source + first, count: count - first) }
        fill += count
        os_unfair_lock_unlock(lock)
    }

    /// Output thread: fills `output` with `count` frames. Returns false, with silence
    /// in `output`, while there is not enough audio buffered.
    @discardableResult
    public func read(into output: UnsafeMutablePointer<Float>, count: Int) -> Bool {
        guard count > 0 else { return false }
        let direct = ratio == 1
        // Interpolation looks one sample ahead.
        let needed = direct ? count : Int(phase + ratio * Double(count)) + 2
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }

        if !primed, fill >= needed + cushion { primed = true }
        guard primed, fill >= needed, needed <= capacity else {
            primed = false
            output.update(repeating: 0, count: count)
            return false
        }
        // Too far behind, for example after a stall: jump forward to the cushion.
        let limit = needed + cushion * 3 + 4096
        if fill > limit {
            let skip = fill - needed - cushion
            readIndex = (readIndex + skip) % capacity
            fill -= skip
        }

        if direct {
            let first = min(count, capacity - readIndex)
            output.update(from: storage + readIndex, count: first)
            if first < count { (output + first).update(from: storage, count: count - first) }
            readIndex = (readIndex + count) % capacity
            fill -= count
            return true
        }

        var position = phase
        for index in 0..<count {
            let whole = Int(position)
            let fraction = Float(position - Double(whole))
            let a = storage[(readIndex + whole) % capacity]
            let b = storage[(readIndex + whole + 1) % capacity]
            output[index] = a + (b - a) * fraction
            position += ratio
        }
        let consumed = Int(position)
        phase = position - Double(consumed)
        readIndex = (readIndex + consumed) % capacity
        fill -= consumed
        return true
    }
}
