import Foundation

/// Conversion between MIDI 1.0 byte messages and the Universal MIDI Packets CoreMIDI uses.
public enum UMP {
    public static func words(fromMIDI1 bytes: [UInt8], group: UInt8 = 0) -> [UInt32] {
        guard let status = bytes.first, status >= 0x80 else { return [] }
        let g = UInt32(group & 0xF) << 24
        func byte(_ index: Int) -> UInt32 { index < bytes.count ? UInt32(bytes[index] & 0x7F) : 0 }

        if status < 0xF0 {
            return [0x2000_0000 | g | UInt32(status) << 16 | byte(1) << 8 | byte(2)]
        }
        if status != 0xF0 {
            return [0x1000_0000 | g | UInt32(status) << 16 | byte(1) << 8 | byte(2)]
        }
        var payload = Array(bytes.dropFirst())
        if payload.last == 0xF7 { payload.removeLast() }
        var words: [UInt32] = []
        var offset = 0
        repeat {
            let chunk = Array(payload[offset..<min(offset + 6, payload.count)])
            let isFirst = offset == 0
            let isLast = offset + 6 >= payload.count
            let form: UInt32 = isFirst && isLast ? 0 : isFirst ? 1 : isLast ? 3 : 2
            func data(_ index: Int) -> UInt32 { index < chunk.count ? UInt32(chunk[index] & 0x7F) : 0 }
            words.append(0x3000_0000 | g | form << 20 | UInt32(chunk.count) << 16 | data(0) << 8 | data(1))
            words.append(data(2) << 24 | data(3) << 16 | data(4) << 8 | data(5))
            offset += 6
        } while offset < payload.count
        return words
    }
}

/// Turns incoming UMP words back into MIDI 1.0 byte messages. Keeps state for SysEx
/// that spans several packets, so use one parser per source.
public struct UMPParser: Sendable {
    private var sysex: [UInt8] = []
    private var inSysex = false

    public init() {}

    public mutating func parse(_ words: UnsafeBufferPointer<UInt32>, emit: ([UInt8]) -> Void) {
        var i = 0
        while i < words.count {
            let word = words[i]
            let type = word >> 28
            let size = UMPParser.wordCount(forType: type)
            guard i + size <= words.count else { return }
            let status = UInt8((word >> 16) & 0xFF)
            let d1 = UInt8((word >> 8) & 0x7F)
            let d2 = UInt8(word & 0x7F)
            switch type {
            case 0x1:
                switch status {
                case 0xF1, 0xF3: emit([status, d1])
                case 0xF2: emit([status, d1, d2])
                default: emit([status])
                }
            case 0x2:
                let kind = status & 0xF0
                emit(kind == 0xC0 || kind == 0xD0 ? [status, d1] : [status, d1, d2])
            case 0x3:
                let form = (word >> 20) & 0xF
                let count = min(6, Int((word >> 16) & 0xF))
                let next = words[i + 1]
                let data: [UInt8] = [UInt8((word >> 8) & 0x7F), UInt8(word & 0x7F),
                                     UInt8((next >> 24) & 0x7F), UInt8((next >> 16) & 0x7F),
                                     UInt8((next >> 8) & 0x7F), UInt8(next & 0x7F)]
                if form == 0 || form == 1 {
                    sysex = [0xF0]
                    inSysex = true
                }
                if inSysex, sysex.count < 65_536 {
                    sysex.append(contentsOf: data[0..<count])
                }
                if (form == 0 || form == 3), inSysex {
                    sysex.append(0xF7)
                    emit(sysex)
                    sysex = []
                    inSysex = false
                }
            default:
                break
            }
            i += size
        }
    }

    public mutating func parse(_ words: [UInt32], emit: ([UInt8]) -> Void) {
        words.withUnsafeBufferPointer { parse($0, emit: emit) }
    }

    private static func wordCount(forType type: UInt32) -> Int {
        switch type {
        case 0x0, 0x1, 0x2, 0x6, 0x7: return 1
        case 0x3, 0x4, 0x8, 0x9, 0xA: return 2
        case 0xB, 0xC: return 3
        default: return 4
        }
    }
}

/// Human-readable descriptions for the log.
public enum MIDIText {
    private static let noteNames = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]

    /// Middle C (60) is C3.
    public static func noteName(_ note: Int) -> String {
        "\(noteNames[((note % 12) + 12) % 12])\(note / 12 - 2)"
    }

    public static func describe(_ bytes: [UInt8]) -> String {
        guard let status = bytes.first else { return "empty" }
        func byte(_ index: Int) -> Int { index < bytes.count ? Int(bytes[index]) : 0 }
        if status < 0xF0 {
            let channel = "ch \(Int(status & 0x0F) + 1)"
            switch status & 0xF0 {
            case 0x80:
                return "Note Off  \(channel)  \(noteName(byte(1))) (\(byte(1)))  vel \(byte(2))"
            case 0x90:
                let name = byte(2) == 0 ? "Note Off" : "Note On "
                return "\(name)  \(channel)  \(noteName(byte(1))) (\(byte(1)))  vel \(byte(2))"
            case 0xA0:
                return "Poly Pressure  \(channel)  \(noteName(byte(1))) (\(byte(1)))  \(byte(2))"
            case 0xB0:
                return "Control Change  \(channel)  CC \(byte(1)) = \(byte(2))"
            case 0xC0:
                return "Program Change  \(channel)  \(byte(1))"
            case 0xD0:
                return "Channel Pressure  \(channel)  \(byte(1))"
            default:
                return "Pitch Bend  \(channel)  \((byte(2) << 7 | byte(1)) - 8192)"
            }
        }
        switch status {
        case 0xF0: return describeSysEx(bytes)
        case 0xF1: return "MTC Quarter Frame  piece \(byte(1) >> 4)  value \(byte(1) & 0xF)"
        case 0xF2: return "Song Position  \(byte(2) << 7 | byte(1))"
        case 0xF3: return "Song Select  \(byte(1))"
        case 0xF6: return "Tune Request"
        case 0xF8: return "Clock"
        case 0xFA: return "Start"
        case 0xFB: return "Continue"
        case 0xFC: return "Stop"
        case 0xFE: return "Active Sensing"
        case 0xFF: return "System Reset"
        default: return "System " + hex(bytes)
        }
    }

    private static func describeSysEx(_ bytes: [UInt8]) -> String {
        if let full = MTC.parseFullFrame(bytes) {
            let rate = FrameRate.fromMTC(rateCode: full.rateCode)
            return "MTC Full Frame  \(full.timecode.string(drop: rate.isDrop))  \(rate.label) fps"
        }
        // Universal real-time: F0 7F <device> <sub-id> ...
        if bytes.count >= 6, bytes[1] == 0x7F {
            let device = bytes[2] == 0x7F ? "all" : "\(bytes[2])"
            if bytes[3] == 0x06 {
                let commands: [UInt8: String] = [0x01: "Stop", 0x02: "Play", 0x03: "Deferred Play", 0x04: "Fast Forward",
                                                 0x05: "Rewind", 0x06: "Record Strobe", 0x07: "Record Exit",
                                                 0x09: "Pause", 0x44: "Locate"]
                return "MMC \(commands[bytes[4]] ?? String(format: "command %02X", bytes[4]))  device \(device)"
            }
            if bytes[3] == 0x02, bytes.count >= 7 {
                let commands: [UInt8: String] = [0x01: "GO", 0x02: "STOP", 0x03: "RESUME", 0x04: "TIMED GO", 0x05: "LOAD",
                                                 0x06: "SET", 0x07: "FIRE", 0x08: "ALL OFF", 0x09: "RESTORE",
                                                 0x0A: "RESET", 0x0B: "GO OFF"]
                let name = commands[bytes[5]] ?? String(format: "command %02X", bytes[5])
                let parts = bytes[6..<bytes.count - 1].split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
                let cue = parts.isEmpty ? "" : "  cue " + parts.joined(separator: " / ")
                return "MSC \(name)\(cue)  device \(device)  format \(String(format: "%02X", bytes[4]))"
            }
        }
        return "SysEx  \(bytes.count) bytes  " + hex(Array(bytes.prefix(24))) + (bytes.count > 24 ? " …" : "")
    }

    public static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}
