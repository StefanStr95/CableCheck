import Foundation

/// MIDI Show Control commands (universal real-time SysEx, sub-ID 02).
public enum MSCCommand: UInt8, CaseIterable, Sendable, Identifiable {
    case go = 0x01, stop = 0x02, resume = 0x03, load = 0x05, allOff = 0x08, reset = 0x0A, goOff = 0x0B

    public var id: UInt8 { rawValue }

    public var label: String {
        switch self {
        case .go: return "GO"
        case .stop: return "STOP"
        case .resume: return "RESUME"
        case .load: return "LOAD"
        case .allOff: return "ALL OFF"
        case .reset: return "RESET"
        case .goOff: return "GO OFF"
        }
    }

    /// ALL OFF and RESET address the whole device and carry no cue number.
    public var takesCue: Bool { self != .allOff && self != .reset }
}

/// MIDI Machine Control commands (universal real-time SysEx, sub-ID 06).
public enum MMCCommand: UInt8, CaseIterable, Sendable, Identifiable {
    case stop = 0x01, play = 0x02, fastForward = 0x04, rewind = 0x05, record = 0x06, recordExit = 0x07, pause = 0x09

    public var id: UInt8 { rawValue }

    public var label: String {
        switch self {
        case .stop: return "STOP"
        case .play: return "PLAY"
        case .fastForward: return "FFWD"
        case .rewind: return "REW"
        case .record: return "REC"
        case .recordExit: return "REC EXIT"
        case .pause: return "PAUSE"
        }
    }
}

public enum ShowControl {
    /// Device ID that every receiver answers to.
    public static let allDevices: UInt8 = 0x7F

    /// Command formats that are common on shows. 7F addresses every type of device.
    public static let formats: [(code: UInt8, name: String)] = [
        (0x7F, "All types"), (0x01, "Lighting"), (0x02, "Moving lights"), (0x10, "Sound"),
        (0x30, "Video"), (0x40, "Projection"), (0x50, "Process control"), (0x60, "Pyro"),
    ]

    /// A cue number may hold digits and dots only, for example "12.5".
    public static func cleanCue(_ text: String) -> String {
        String(text.filter { $0.isASCII && ($0.isNumber || $0 == ".") })
    }

    /// F0 7F <device> 02 <format> <command> <cue> [00 <list> [00 <path>]] F7
    public static func msc(_ command: MSCCommand, device: UInt8, format: UInt8,
                           cue: String = "", list: String = "", path: String = "") -> [UInt8] {
        var bytes: [UInt8] = [0xF0, 0x7F, device & 0x7F, 0x02, format & 0x7F, command.rawValue]
        if command.takesCue {
            let parts = [cleanCue(cue), cleanCue(list), cleanCue(path)]
            // A later part needs the ones before it, so stop at the first empty one.
            let used = parts.prefix { !$0.isEmpty }
            bytes += used.map { Array($0.utf8) }.joined(separator: [0])
        }
        bytes.append(0xF7)
        return bytes
    }

    /// F0 7F <device> 06 <command> F7
    public static func mmc(_ command: MMCCommand, device: UInt8) -> [UInt8] {
        [0xF0, 0x7F, device & 0x7F, 0x06, command.rawValue, 0xF7]
    }
}

/// Measures the tempo of incoming MIDI clock (24 clocks per quarter note).
public struct TempoMeter: Sendable {
    /// Clocks further apart than this mean the clock stopped and a new measurement starts.
    public static let timeout = 0.5

    private var times: [Double] = []
    public private(set) var bpm: Double?
    /// Time of the latest clock, in the same seconds that were passed in.
    public private(set) var last: Double = 0

    public init() {}

    public mutating func clock(at seconds: Double) {
        if !times.isEmpty, seconds - last > TempoMeter.timeout || seconds < last {
            times.removeAll(keepingCapacity: true)
            bpm = nil
        }
        times.append(seconds)
        last = seconds
        // Four beats at most, so jitter averages out.
        if times.count > 97 { times.removeFirst(times.count - 97) }
        guard times.count >= 25 else { return }

        // When the last beat differs clearly from the average, the tempo changed: follow it at once.
        let lastBeat = seconds - times[times.count - 25]
        if let current = bpm, lastBeat > 0, abs(60 / lastBeat - current) > current * 0.03 {
            times.removeFirst(times.count - 25)
        }
        let span = seconds - times[0]
        if span > 0 { bpm = 60 * Double(times.count - 1) / (span * 24) }
    }

    /// True while clocks keep arriving.
    public func isRunning(at seconds: Double) -> Bool {
        !times.isEmpty && seconds - last <= TempoMeter.timeout
    }
}
