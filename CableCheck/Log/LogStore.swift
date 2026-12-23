import Foundation
import SwiftUI

enum LogChannel: String, CaseIterable, Identifiable, Hashable {
    case audio = "AUDIO"
    case ltc = "LTC"
    case mtc = "MTC"
    /// Art-Net timecode.
    case atc = "ATC"
    case osc = "OSC"
    case midi = "MIDI"
    /// Art-Net and sACN.
    case dmx = "DMX"
    /// Raw UDP and TCP data.
    case net = "NET"
    /// The network clock.
    case ptp = "PTP"
    case system = "SYS"

    var id: String { rawValue }

    /// What the short name stands for, as a tooltip.
    var help: String {
        switch self {
        case .audio: return "Audio inputs and outputs"
        case .ltc: return "Linear timecode on audio channels"
        case .mtc: return "MIDI timecode"
        case .atc: return "Art-Net timecode"
        case .osc: return "Open Sound Control"
        case .midi: return "MIDI messages and ports"
        case .dmx: return "DMX over Art-Net and sACN"
        case .net: return "Raw UDP and TCP data"
        case .ptp: return "PTP network clock of Dante, AES67 and Milan"
        case .system: return "Messages of the app itself"
        }
    }
}

enum LogDirection: String {
    case input = "IN"
    case output = "OUT"
    case info = ""
}

struct LogEntry: Identifiable {
    let id: UInt64
    let time: String
    let channel: LogChannel
    let direction: LogDirection
    let source: String
    let text: String

    /// What the connection filter matches on.
    var connection: String { "\(channel.rawValue) · \(source)" }
}

/// Collects log lines from any thread and publishes them to the UI in batches.
final class LogStore: ObservableObject {
    static let capacity = 5000

    @Published private(set) var visible: [LogEntry] = []
    @Published private(set) var connections: [String] = []
    @Published var enabledChannels = Set(LogChannel.allCases) { didSet { refilter() } }
    @Published var showInput = true { didSet { refilter() } }
    @Published var showOutput = true { didSet { refilter() } }
    @Published var connection = "" { didSet { refilter() } }
    @Published var search = "" { didSet { refilter() } }
    @Published var paused = false { didSet { if !paused { refilter() } } }

    private var all: [LogEntry] = []
    private var pending: [LogEntry] = []
    private var knownConnections = Set<String>()
    private var nextID: UInt64 = 0
    private let lock = UnfairLock()
    private let echo = ProcessInfo.processInfo.environment["CABLECHECK_STDOUT"] != nil
    private let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    /// Thread-safe. A line without a direction.
    func log(_ channel: LogChannel, source: String = "", _ text: String) {
        log(channel, .info, source: source, text)
    }

    /// Thread-safe.
    func log(_ channel: LogChannel, _ direction: LogDirection, source: String = "", _ text: String) {
        lock.lock()
        let entry = LogEntry(id: nextID, time: formatter.string(from: Date()), channel: channel,
                             direction: direction, source: source, text: text)
        nextID += 1
        pending.append(entry)
        lock.unlock()
        if echo {
            print("\(entry.time) \(channel.rawValue) \(direction.rawValue) [\(source)] \(text)")
            fflush(stdout)
        }
    }

    /// Main thread, called from the display timer.
    func flush() {
        let batch: [LogEntry] = lock.withLock {
            let batch = pending
            pending.removeAll(keepingCapacity: true)
            return batch
        }
        guard !batch.isEmpty else { return }
        all.append(contentsOf: batch)
        if all.count > LogStore.capacity { all.removeFirst(all.count - LogStore.capacity) }

        var added = false
        for entry in batch where !entry.source.isEmpty && knownConnections.count < 300 {
            if knownConnections.insert(entry.connection).inserted { added = true }
        }
        if added { connections = knownConnections.sorted() }

        guard !paused else { return }
        let matching = batch.filter(matches)
        guard !matching.isEmpty else { return }
        var next = visible
        next.append(contentsOf: matching)
        if next.count > LogStore.capacity { next.removeFirst(next.count - LogStore.capacity) }
        visible = next
    }

    func clear() {
        all.removeAll()
        visible = []
    }

    func toggle(_ channel: LogChannel) {
        if enabledChannels.contains(channel) {
            enabledChannels.remove(channel)
        } else {
            enabledChannels.insert(channel)
        }
    }

    private func refilter() {
        visible = all.filter(matches)
    }

    private func matches(_ entry: LogEntry) -> Bool {
        guard enabledChannels.contains(entry.channel) else { return false }
        if entry.direction == .input && !showInput { return false }
        if entry.direction == .output && !showOutput { return false }
        if !connection.isEmpty && entry.connection != connection { return false }
        if !search.isEmpty {
            return entry.text.localizedCaseInsensitiveContains(search)
                || entry.source.localizedCaseInsensitiveContains(search)
        }
        return true
    }
}

struct ActivityKey: Hashable {
    let channel: LogChannel
    let output: Bool
}

/// Drives the activity LEDs in the header. `mark` is thread-safe.
final class ActivityStore: ObservableObject {
    @Published private(set) var lit: Set<ActivityKey> = []

    private var last: [ActivityKey: UInt64] = [:]
    private let lock = UnfairLock()

    func mark(_ channel: LogChannel, output: Bool) {
        let now = HostTime.now()
        lock.withLock { last[ActivityKey(channel: channel, output: output)] = now }
    }

    func tick() {
        let now = HostTime.now()
        let active: Set<ActivityKey> = lock.withLock {
            Set(last.filter { HostTime.elapsed(from: $0.value, to: now) < 0.15 }.keys)
        }
        if active != lit { lit = active }
    }
}
