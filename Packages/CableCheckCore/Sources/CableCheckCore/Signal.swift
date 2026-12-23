import Foundation

public enum Decibels {
    public static func toLinear(_ db: Double) -> Double {
        pow(10, db / 20)
    }

    public static func fromLinear(_ value: Float, floor: Float = -120) -> Float {
        value <= 0 ? floor : max(floor, 20 * log10(value))
    }

    /// Lowest level a meter still shows: one step of a 24-bit word.
    public static let meterFloor: Float = -144
    /// Reading for digital silence, below everything a meter shows.
    public static let silence: Float = -150

    /// Level for a meter. Any sample that is not zero reads at least `meterFloor`,
    /// so the faintest signal still shows up; only true digital silence reads `silence`.
    public static func meter(_ value: Float) -> Float {
        value > 0 ? max(meterFloor, 20 * log10(value)) : silence
    }
}

public enum Waveform: String, CaseIterable, Codable, Sendable, Identifiable {
    case sine, pink, white

    public var id: String { rawValue }
    public var label: String { rawValue.uppercased() }
}

/// Test-signal source. Every waveform has a peak of 1.0, so the level that is set is the
/// level a peak meter reads, and no setting up to 0 dBFS clips.
/// Pink noise has no fixed peak of its own: it runs 12 dB below its peak on average
/// (`pinkCrest`), and the rare sample above that is held at the peak.
/// Safe to call from a real-time thread.
public struct SignalGenerator {
    private var phase: Double = 0
    private var rng: UInt32
    private var b0: Float = 0, b1: Float = 0, b2: Float = 0, b3: Float = 0, b4: Float = 0, b5: Float = 0, b6: Float = 0
    private var pinkScale: Float = 1
    /// Peak to RMS ratio of the pink noise: 4, which is 12 dB.
    public static let pinkCrest: Float = 4

    public init(seed: UInt32 = 0x1234_ABCD) {
        rng = seed == 0 ? 1 : seed
        for _ in 0..<4096 { _ = nextPink() }
        var sum: Float = 0
        let count = 1 << 16
        for _ in 0..<count {
            let value = nextPink()
            sum += value * value
        }
        pinkScale = 1 / SignalGenerator.pinkCrest / (sum / Float(count)).squareRoot()
    }

    private mutating func nextWhite() -> Float {
        rng ^= rng << 13
        rng ^= rng >> 17
        rng ^= rng << 5
        return Float(rng) / Float(UInt32.max) * 2 - 1
    }

    /// Paul Kellet's pink filter.
    private mutating func nextPink() -> Float {
        let white = nextWhite()
        b0 = 0.99886 * b0 + white * 0.0555179
        b1 = 0.99332 * b1 + white * 0.0750759
        b2 = 0.96900 * b2 + white * 0.1538520
        b3 = 0.86650 * b3 + white * 0.3104856
        b4 = 0.55000 * b4 + white * 0.5329522
        b5 = -0.7616 * b5 - white * 0.0168980
        let pink = b0 + b1 + b2 + b3 + b4 + b5 + b6 + white * 0.5362
        b6 = white * 0.115926
        return pink
    }

    public mutating func render(into out: UnsafeMutablePointer<Float>, count: Int,
                                waveform: Waveform, frequency: Double, sampleRate: Double) {
        switch waveform {
        case .sine:
            let increment = 2 * Double.pi * frequency / sampleRate
            var p = phase
            for i in 0..<count {
                out[i] = Float(sin(p))
                p += increment
            }
            phase = p.truncatingRemainder(dividingBy: 2 * Double.pi)
        case .white:
            for i in 0..<count { out[i] = nextWhite() }
        case .pink:
            for i in 0..<count { out[i] = min(1, max(-1, nextPink() * pinkScale)) }
        }
    }
}
