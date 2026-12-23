import Foundation

/// One 80-bit SMPTE 12M linear timecode word.
public struct LTCFrame: Equatable, Sendable {
    /// Bits 64...79 with bit 64 in the least significant position.
    public static let syncWord: UInt16 = 0xBFFC

    public var timecode: Timecode
    public var dropFrame: Bool
    public var colorFrame: Bool
    /// Eight user-bit groups, group 1 in the lowest nibble.
    public var userBits: UInt32

    public init(timecode: Timecode, dropFrame: Bool = false, colorFrame: Bool = false, userBits: UInt32 = 0) {
        self.timecode = timecode
        self.dropFrame = dropFrame
        self.colorFrame = colorFrame
        self.userBits = userBits
    }

    /// Bits 0...63 of the word, bit 0 in the least significant position.
    public func dataBits(nominalRate: Int) -> UInt64 {
        var value: UInt64 = 0
        func put(_ field: Int, _ shift: Int) {
            value |= UInt64(field) << UInt64(shift)
        }
        put(timecode.frames % 10, 0)
        put(timecode.frames / 10, 8)
        if dropFrame { put(1, 10) }
        if colorFrame { put(1, 11) }
        put(timecode.seconds % 10, 16)
        put(timecode.seconds / 10, 24)
        put(timecode.minutes % 10, 32)
        put(timecode.minutes / 10, 40)
        put(timecode.hours % 10, 48)
        put(timecode.hours / 10, 56)
        for group in 0..<8 {
            put(Int((userBits >> UInt32(4 * group)) & 0xF), 4 + 8 * group)
        }
        // Polarity correction keeps the number of ones even, so every word starts with the same edge.
        let ones = value.nonzeroBitCount + LTCFrame.syncWord.nonzeroBitCount
        if ones % 2 != 0 {
            put(1, nominalRate == 25 ? 59 : 27)
        }
        return value
    }

    /// Decodes bits 0...63. Returns nil when the BCD fields are out of range.
    public init?(dataBits lo: UInt64) {
        func field(_ shift: UInt64, _ mask: UInt64) -> Int {
            Int((lo >> shift) & mask)
        }
        let frameUnits = field(0, 0xF), frameTens = field(8, 0x3)
        let secondUnits = field(16, 0xF), secondTens = field(24, 0x7)
        let minuteUnits = field(32, 0xF), minuteTens = field(40, 0x7)
        let hourUnits = field(48, 0xF), hourTens = field(56, 0x3)
        guard frameUnits < 10, secondUnits < 10, minuteUnits < 10, hourUnits < 10 else { return nil }
        let tc = Timecode(hours: hourTens * 10 + hourUnits,
                          minutes: minuteTens * 10 + minuteUnits,
                          seconds: secondTens * 10 + secondUnits,
                          frames: frameTens * 10 + frameUnits)
        guard tc.hours < 24, tc.minutes < 60, tc.seconds < 60, tc.frames < 30 else { return nil }
        var ub: UInt32 = 0
        for group in 0..<8 {
            ub |= UInt32((lo >> UInt64(4 + 8 * group)) & 0xF) << UInt32(4 * group)
        }
        self.init(timecode: tc, dropFrame: field(10, 1) == 1, colorFrame: field(11, 1) == 1, userBits: ub)
    }

    public var userBitsString: String {
        (0..<8).reversed().map { String((userBits >> UInt32(4 * $0)) & 0xF, radix: 16, uppercase: true) }.joined()
    }
}

/// Renders LTC as biphase-mark audio. Safe to call from a real-time thread:
/// nothing is allocated after `init`.
public struct LTCEncoder {
    public let sampleRate: Double
    private var halfCells: [Float]
    private var position: Double = 0
    private var samplesPerFrame: Double = 0
    private var active = false
    private var polarity: Float = 1
    private var filtered: Float = 0
    private let smoothing: Float

    public init(sampleRate: Double) {
        self.sampleRate = sampleRate
        halfCells = [Float](repeating: 0, count: 160)
        // Soften the edges to roughly the 40 µs rise time the standard asks for.
        smoothing = Float(1 - exp(-1 / (sampleRate * 20e-6)))
    }

    public mutating func reset() {
        active = false
        position = 0
    }

    private mutating func load(_ frame: LTCFrame, rate: FrameRate) {
        samplesPerFrame = sampleRate / rate.real
        let lo = frame.dataBits(nominalRate: rate.nominal)
        let hi = UInt64(LTCFrame.syncWord)
        for bit in 0..<80 {
            let one = bit < 64 ? (lo >> UInt64(bit)) & 1 == 1 : (hi >> UInt64(bit - 64)) & 1 == 1
            polarity = -polarity
            halfCells[2 * bit] = polarity
            if one { polarity = -polarity }
            halfCells[2 * bit + 1] = polarity
        }
    }

    /// Writes `count` samples in the range -1...1.
    /// `nextFrame` is asked at every word boundary, with the offset of that boundary
    /// inside this call. Returning nil outputs silence until a frame is available again.
    public mutating func render(into out: UnsafeMutablePointer<Float>, count: Int,
                                nextFrame: (_ sampleOffset: Int) -> (frame: LTCFrame, rate: FrameRate)?) {
        var i = 0
        while i < count {
            if !active {
                guard let next = nextFrame(i) else {
                    while i < count {
                        filtered -= filtered * smoothing
                        out[i] = filtered
                        i += 1
                    }
                    return
                }
                load(next.frame, rate: next.rate)
                position = 0
                active = true
            }
            let scale = 160.0 / samplesPerFrame
            while i < count && position < samplesPerFrame {
                let index = min(159, Int(position * scale))
                filtered += (halfCells[index] - filtered) * smoothing
                out[i] = filtered
                position += 1
                i += 1
            }
            if position >= samplesPerFrame {
                position -= samplesPerFrame
                if let next = nextFrame(i) {
                    load(next.frame, rate: next.rate)
                } else {
                    active = false
                }
            }
        }
    }
}

public struct LTCDecodedFrame: Sendable {
    public var frame: LTCFrame
    /// Position of the end of the word, in samples since the decoder was created.
    public var endSample: Double
    /// Length of this word in samples, 0 when the previous word was not received.
    public var samplesPerFrame: Double
}

/// Decodes LTC from audio samples. Safe to call from a real-time thread.
public struct LTCDecoder {
    public let sampleRate: Double
    /// Signals below this peak level are ignored (default -60 dBFS).
    public var minimumLevel: Float = 0.001

    private var sampleCount: Int64 = 0
    private var envelope: Float = 0
    private let envelopeDecay: Float
    private var high = false
    private var previous: Float = 0
    private var lastTransition: Double = 0
    private var period: Double
    private let minPeriod: Double
    private let maxPeriod: Double
    private var halfPending = false
    private var lo: UInt64 = 0
    private var hi: UInt16 = 0
    private var bitsInRegister = 0
    private var bitsSinceSync = -1
    private var lastSyncTime: Double = 0

    public init(sampleRate: Double) {
        self.sampleRate = sampleRate
        // Bit cells run between 1920 Hz (24 fps) and 2400 Hz (30 fps).
        period = sampleRate / 2160
        minPeriod = sampleRate / 2400 / 1.15
        maxPeriod = sampleRate / 1920 * 1.15
        envelopeDecay = Float(exp(log(0.5) / (0.02 * sampleRate)))
    }

    public mutating func reset() {
        halfPending = false
        lo = 0
        hi = 0
        bitsInRegister = 0
        bitsSinceSync = -1
        period = sampleRate / 2160
        envelope = 0
    }

    public mutating func process(_ samples: UnsafePointer<Float>, count: Int, stride: Int = 1,
                                 onFrame: (LTCDecodedFrame) -> Void) {
        for i in 0..<count {
            let x = samples[i * stride]
            let magnitude = abs(x)
            envelope = magnitude > envelope ? magnitude : envelope * envelopeDecay
            let threshold = max(envelope * 0.3, minimumLevel)
            var crossing: Float?
            if high {
                if x < -threshold { high = false; crossing = -threshold }
            } else {
                if x > threshold { high = true; crossing = threshold }
            }
            if let level = crossing {
                let span = x - previous
                let fraction = span != 0 ? Double((level - previous) / span) : 1
                let time = Double(sampleCount) - 1 + min(1, max(0, fraction))
                let interval = time - lastTransition
                lastTransition = time
                handle(interval: interval, at: time, onFrame: onFrame)
            }
            previous = x
            sampleCount += 1
        }
    }

    private mutating func handle(interval: Double, at time: Double, onFrame: (LTCDecodedFrame) -> Void) {
        if interval > period * 1.6 || interval < period * 0.25 {
            // Dropout or glitch: start over.
            halfPending = false
            bitsInRegister = 0
            bitsSinceSync = -1
            return
        }
        if interval < period * 0.75 {
            period += (2 * interval - period) * 0.05
            if halfPending {
                halfPending = false
                push(bit: 1, at: time, onFrame: onFrame)
            } else {
                halfPending = true
            }
        } else {
            period += (interval - period) * 0.05
            // A full cell while waiting for a second half means we were out of phase.
            halfPending = false
            push(bit: 0, at: time, onFrame: onFrame)
        }
        period = min(maxPeriod, max(minPeriod, period))
    }

    private mutating func push(bit: UInt16, at time: Double, onFrame: (LTCDecodedFrame) -> Void) {
        lo = (lo >> 1) | (UInt64(hi & 1) << 63)
        hi = (hi >> 1) | (bit << 15)
        if bitsInRegister < 80 { bitsInRegister += 1 }
        if bitsSinceSync >= 0 { bitsSinceSync += 1 }
        guard hi == LTCFrame.syncWord else { return }
        let aligned = bitsSinceSync == 80
        let length = aligned ? time - lastSyncTime : 0
        let firstWord = bitsSinceSync < 0 && bitsInRegister >= 80
        bitsSinceSync = 0
        lastSyncTime = time
        guard aligned || firstWord, let frame = LTCFrame(dataBits: lo) else { return }
        onFrame(LTCDecodedFrame(frame: frame, endSample: time, samplesPerFrame: length))
    }
}
