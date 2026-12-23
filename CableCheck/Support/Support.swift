import Foundation
import os

/// Small wrapper so the lock can be shared with real-time threads.
final class UnfairLock {
    private let pointer: os_unfair_lock_t

    init() {
        pointer = .allocate(capacity: 1)
        pointer.initialize(to: os_unfair_lock())
    }

    deinit {
        pointer.deinitialize(count: 1)
        pointer.deallocate()
    }

    func lock() { os_unfair_lock_lock(pointer) }
    func unlock() { os_unfair_lock_unlock(pointer) }
    func tryLock() -> Bool { os_unfair_lock_trylock(pointer) }

    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        os_unfair_lock_lock(pointer)
        defer { os_unfair_lock_unlock(pointer) }
        return try body()
    }
}

enum HostTime {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static func now() -> UInt64 { mach_absolute_time() }

    static func seconds(_ ticks: UInt64) -> Double {
        Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1e9
    }

    static func ticks(seconds: Double) -> UInt64 {
        UInt64(max(0, seconds) * 1e9 * Double(timebase.denom) / Double(timebase.numer))
    }

    /// Seconds from `earlier` to `later`, 0 when `later` is not after `earlier`.
    static func elapsed(from earlier: UInt64, to later: UInt64) -> Double {
        later > earlier ? seconds(later - earlier) : 0
    }
}

enum ThreadPriority {
    /// Gives the calling thread time-constraint scheduling, as audio threads have. A thread that
    /// sends on a timetable (MIDI clock, MTC, Art-Net timecode) then wakes up within a fraction
    /// of a millisecond of its deadline, also while the Mac is busy. It must sleep between sends.
    static func makeCurrentThreadTimeCritical() {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let ticksPerMillisecond = 1_000_000 * Double(timebase.denom) / Double(timebase.numer)
        var policy = thread_time_constraint_policy_data_t(
            period: 0,
            computation: UInt32(0.2 * ticksPerMillisecond),
            constraint: UInt32(1.0 * ticksPerMillisecond),
            preemptible: 1)
        let count = mach_msg_type_number_t(MemoryLayout<thread_time_constraint_policy_data_t>.size / MemoryLayout<integer_t>.size)
        let thread = mach_thread_self()
        _ = withUnsafeMutablePointer(to: &policy) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_policy_set(thread, thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY), $0, count)
            }
        }
        mach_port_deallocate(mach_task_self_, thread)
    }
}

/// Fixed-size queue from a real-time producer to the main thread.
/// The producer never blocks: when the lock is busy or the queue is full the item is dropped.
final class RTQueue<Element> {
    private var storage: [Element?]
    private var head = 0
    private var count = 0
    private let lock = UnfairLock()

    init(capacity: Int) {
        storage = [Element?](repeating: nil, count: capacity)
    }

    func push(_ element: Element) {
        guard lock.tryLock() else { return }
        if count < storage.count {
            storage[(head + count) % storage.count] = element
            count += 1
        }
        lock.unlock()
    }

    func drain() -> [Element] {
        lock.withLock {
            var result: [Element] = []
            result.reserveCapacity(count)
            while count > 0 {
                if let element = storage[head] { result.append(element) }
                storage[head] = nil
                head = (head + 1) % storage.count
                count -= 1
            }
            return result
        }
    }
}

enum Defaults {
    static let store = UserDefaults.standard

    static func string(_ key: String) -> String? { store.string(forKey: key) }
    static func double(_ key: String, default value: Double) -> Double {
        store.object(forKey: key) == nil ? value : store.double(forKey: key)
    }
    static func int(_ key: String, default value: Int) -> Int {
        store.object(forKey: key) == nil ? value : store.integer(forKey: key)
    }
    static func bool(_ key: String, default value: Bool) -> Bool {
        store.object(forKey: key) == nil ? value : store.bool(forKey: key)
    }
    static func set(_ value: Any?, _ key: String) { store.set(value, forKey: key) }
}
