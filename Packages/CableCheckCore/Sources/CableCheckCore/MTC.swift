import Foundation

public enum MTC {
    /// Data byte of a quarter-frame message (status 0xF1) for one of the eight pieces.
    public static func quarterFrameData(piece: Int, timecode: Timecode, rateCode: UInt8) -> UInt8 {
        let nibble: Int
        switch piece & 7 {
        case 0: nibble = timecode.frames & 0xF
        case 1: nibble = (timecode.frames >> 4) & 0x1
        case 2: nibble = timecode.seconds & 0xF
        case 3: nibble = (timecode.seconds >> 4) & 0x3
        case 4: nibble = timecode.minutes & 0xF
        case 5: nibble = (timecode.minutes >> 4) & 0x3
        case 6: nibble = timecode.hours & 0xF
        default: nibble = ((timecode.hours >> 4) & 0x1) | (Int(rateCode & 0x3) << 1)
        }
        return UInt8((piece & 7) << 4 | nibble)
    }

    /// Full-frame SysEx: F0 7F 7F 01 01 hr mn sc fr F7
    public static func fullFrameMessage(timecode: Timecode, rateCode: UInt8) -> [UInt8] {
        [0xF0, 0x7F, 0x7F, 0x01, 0x01,
         UInt8((Int(rateCode & 0x3) << 5) | (timecode.hours & 0x1F)),
         UInt8(timecode.minutes & 0x3F), UInt8(timecode.seconds & 0x3F), UInt8(timecode.frames & 0x1F),
         0xF7]
    }

    public static func parseFullFrame(_ bytes: [UInt8]) -> (timecode: Timecode, rateCode: UInt8)? {
        guard bytes.count == 10, bytes[0] == 0xF0, bytes[1] == 0x7F, bytes[3] == 0x01, bytes[4] == 0x01,
              bytes[9] == 0xF7 else { return nil }
        let tc = Timecode(hours: Int(bytes[5] & 0x1F), minutes: Int(bytes[6]), seconds: Int(bytes[7]), frames: Int(bytes[8]))
        return (tc, (bytes[5] >> 5) & 0x3)
    }
}

/// Assembles quarter-frame messages into running timecode.
public struct MTCDecoder: Sendable {
    public struct Result: Equatable, Sendable {
        public var timecode: Timecode
        public var rateCode: UInt8
        public var rate: FrameRate { FrameRate.fromMTC(rateCode: rateCode) }
    }

    private var nibbles: [UInt8] = [UInt8](repeating: 0, count: 8)
    private var mask: UInt8 = 0
    private var lastPiece = -1
    private var lastComplete: Result?

    public init() {}

    public mutating func reset() {
        mask = 0
        lastPiece = -1
        lastComplete = nil
    }

    /// Feed the data byte of an F1 message. Returns the current time once per frame
    /// while the stream is running forward.
    public mutating func quarterFrame(_ data: UInt8) -> Result? {
        let piece = Int(data >> 4) & 7
        if lastPiece >= 0, piece != (lastPiece + 1) & 7 {
            mask = 0
            lastComplete = nil
        }
        lastPiece = piece
        if piece == 0 { mask = 0 }
        nibbles[piece] = data & 0xF
        mask |= 1 << UInt8(piece)

        if piece == 7, mask == 0xFF {
            let rateCode = (nibbles[7] >> 1) & 0x3
            let rate = FrameRate.fromMTC(rateCode: rateCode)
            let sent = Timecode(hours: Int(nibbles[6]) | Int(nibbles[7] & 0x1) << 4,
                                minutes: Int(nibbles[4]) | Int(nibbles[5] & 0x3) << 4,
                                seconds: Int(nibbles[2]) | Int(nibbles[3] & 0x3) << 4,
                                frames: Int(nibbles[0]) | Int(nibbles[1] & 0x1) << 4)
            guard sent.hours < 24, sent.minutes < 60, sent.seconds < 60, sent.frames < rate.nominal else {
                lastComplete = nil
                return nil
            }
            // The eight pieces took two frames to arrive.
            let result = Result(timecode: sent.adding(2, rate: rate), rateCode: rateCode)
            lastComplete = result
            return result
        }
        if piece == 3, mask & 0x0F == 0x0F, let previous = lastComplete {
            return Result(timecode: previous.timecode.adding(1, rate: previous.rate), rateCode: previous.rateCode)
        }
        return nil
    }
}
