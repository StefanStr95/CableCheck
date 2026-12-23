import Foundation

/// The timecode formats used on shows. `nominal` is the frame count per second
/// used for numbering, `real` is the actual frame frequency on the wire.
public enum FrameRate: String, CaseIterable, Codable, Sendable, Identifiable {
    case fps23976 = "23.976"
    case fps24 = "24"
    case fps25 = "25"
    case fps2997df = "29.97df"
    case fps2997 = "29.97"
    case fps30 = "30"

    public var id: String { rawValue }

    public var nominal: Int {
        switch self {
        case .fps23976, .fps24: return 24
        case .fps25: return 25
        case .fps2997df, .fps2997, .fps30: return 30
        }
    }

    public var real: Double {
        switch self {
        case .fps23976: return 24000.0 / 1001.0
        case .fps24: return 24
        case .fps25: return 25
        case .fps2997df, .fps2997: return 30000.0 / 1001.0
        case .fps30: return 30
        }
    }

    public var isDrop: Bool { self == .fps2997df }

    public var label: String {
        switch self {
        case .fps23976: return "23.976"
        case .fps24: return "24"
        case .fps25: return "25"
        case .fps2997df: return "29.97 DF"
        case .fps2997: return "29.97 ND"
        case .fps30: return "30"
        }
    }

    /// MTC only knows four rate types; pulled-down rates share the code of their nominal rate.
    public var mtcRateCode: UInt8 {
        switch self {
        case .fps23976, .fps24: return 0
        case .fps25: return 1
        case .fps2997df: return 2
        case .fps2997, .fps30: return 3
        }
    }

    public var framesPerDay: Int {
        isDrop ? 2_589_408 : nominal * 86_400
    }

    public static func fromMTC(rateCode: UInt8) -> FrameRate {
        switch rateCode & 0x03 {
        case 0: return .fps24
        case 1: return .fps25
        case 2: return .fps2997df
        default: return .fps30
        }
    }

    /// Picks the format that matches a measured frame frequency.
    /// - Parameters:
    ///   - measuredFPS: frames per second as measured against the local clock
    ///   - drop: the drop-frame flag carried in the signal
    ///   - nominal: restricts the candidates to one numbering (24, 25 or 30) when known
    public static func classify(measuredFPS: Double, drop: Bool, nominal: Int? = nil) -> FrameRate? {
        if drop {
            return abs(measuredFPS - 29.97) / 29.97 < 0.03 ? .fps2997df : nil
        }
        var best: FrameRate?
        var bestError = Double.infinity
        for rate in FrameRate.allCases where !rate.isDrop {
            if let nominal, rate.nominal != nominal { continue }
            let error = abs(measuredFPS - rate.real) / rate.real
            if error < bestError {
                bestError = error
                best = rate
            }
        }
        return bestError < 0.03 ? best : nil
    }
}

public struct Timecode: Equatable, Hashable, Sendable, CustomStringConvertible {
    public var hours: Int
    public var minutes: Int
    public var seconds: Int
    public var frames: Int

    public static let zero = Timecode(hours: 0, minutes: 0, seconds: 0, frames: 0)

    public init(hours: Int, minutes: Int, seconds: Int, frames: Int) {
        self.hours = hours
        self.minutes = minutes
        self.seconds = seconds
        self.frames = frames
    }

    /// Builds the timecode for a frame count since midnight, wrapping at 24 hours.
    public init(frameNumber: Int, rate: FrameRate) {
        let perDay = rate.framesPerDay
        var fn = frameNumber % perDay
        if fn < 0 { fn += perDay }
        if rate.isDrop {
            // 17982 frames per ten minutes, 1798 per dropped minute
            let tenMinutes = fn / 17982
            let rest = fn % 17982
            fn += 18 * tenMinutes
            if rest > 1 { fn += 2 * ((rest - 2) / 1798) }
        }
        let n = rate.nominal
        frames = fn % n
        let totalSeconds = fn / n
        seconds = totalSeconds % 60
        minutes = (totalSeconds / 60) % 60
        hours = (totalSeconds / 3600) % 24
    }

    public func frameNumber(rate: FrameRate) -> Int {
        var fn = ((hours * 60 + minutes) * 60 + seconds) * rate.nominal + frames
        if rate.isDrop {
            let totalMinutes = hours * 60 + minutes
            fn -= 2 * (totalMinutes - totalMinutes / 10)
        }
        return fn
    }

    public func adding(_ count: Int, rate: FrameRate) -> Timecode {
        Timecode(frameNumber: frameNumber(rate: rate) + count, rate: rate)
    }

    public func isValid(rate: FrameRate) -> Bool {
        guard (0..<24).contains(hours), (0..<60).contains(minutes),
              (0..<60).contains(seconds), (0..<rate.nominal).contains(frames) else { return false }
        if rate.isDrop, seconds == 0, frames < 2, minutes % 10 != 0 { return false }
        return true
    }

    public func string(drop: Bool = false) -> String {
        String(format: "%02d:%02d:%02d%@%02d", hours, minutes, seconds, drop ? ";" : ":", frames)
    }

    public var description: String { string() }

    /// Accepts "hh:mm:ss:ff" with any separators, or a plain digit string (right aligned).
    public init?(string: String) {
        let digits = string.filter(\.isNumber)
        guard !digits.isEmpty, digits.count <= 8 else { return nil }
        let padded = String(repeating: "0", count: 8 - digits.count) + digits
        let values = stride(from: 0, to: 8, by: 2).compactMap { offset -> Int? in
            let start = padded.index(padded.startIndex, offsetBy: offset)
            let end = padded.index(start, offsetBy: 2)
            return Int(padded[start..<end])
        }
        guard values.count == 4 else { return nil }
        self.init(hours: values[0], minutes: values[1], seconds: values[2], frames: values[3])
    }
}
