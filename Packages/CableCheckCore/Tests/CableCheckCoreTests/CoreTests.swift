import XCTest
@testable import CableCheckCore

final class TimecodeTests: XCTestCase {
    func testFrameNumberRoundTrip() {
        for rate in FrameRate.allCases {
            for frame in stride(from: 0, to: rate.framesPerDay, by: 997) {
                let tc = Timecode(frameNumber: frame, rate: rate)
                XCTAssertTrue(tc.isValid(rate: rate), "\(tc) invalid at \(rate)")
                XCTAssertEqual(tc.frameNumber(rate: rate), frame, "\(tc) at \(rate)")
            }
        }
    }

    func testDropFrameSkipsFrameNumbers() {
        let rate = FrameRate.fps2997df
        XCTAssertEqual(Timecode(hours: 0, minutes: 0, seconds: 59, frames: 29).adding(1, rate: rate),
                       Timecode(hours: 0, minutes: 1, seconds: 0, frames: 2))
        XCTAssertEqual(Timecode(hours: 0, minutes: 9, seconds: 59, frames: 29).adding(1, rate: rate),
                       Timecode(hours: 0, minutes: 10, seconds: 0, frames: 0))
        XCTAssertEqual(Timecode(hours: 1, minutes: 0, seconds: 0, frames: 0).frameNumber(rate: rate), 107_892)
    }

    func testWrapsAtMidnight() {
        for rate in FrameRate.allCases {
            let last = Timecode(hours: 23, minutes: 59, seconds: 59, frames: rate.nominal - 1)
            XCTAssertEqual(last.adding(1, rate: rate), .zero)
            XCTAssertEqual(Timecode.zero.adding(-1, rate: rate), last)
        }
    }

    func testParsing() {
        XCTAssertEqual(Timecode(string: "01:02:03:04"), Timecode(hours: 1, minutes: 2, seconds: 3, frames: 4))
        XCTAssertEqual(Timecode(string: "10;00;00;02"), Timecode(hours: 10, minutes: 0, seconds: 0, frames: 2))
        XCTAssertEqual(Timecode(string: "1000"), Timecode(hours: 0, minutes: 0, seconds: 10, frames: 0))
        XCTAssertNil(Timecode(string: "abc"))
        XCTAssertEqual(Timecode(hours: 1, minutes: 2, seconds: 3, frames: 4).string(drop: true), "01:02:03;04")
    }

    func testClassify() {
        XCTAssertEqual(FrameRate.classify(measuredFPS: 23.976, drop: false), .fps23976)
        XCTAssertEqual(FrameRate.classify(measuredFPS: 24.0005, drop: false), .fps24)
        XCTAssertEqual(FrameRate.classify(measuredFPS: 25.0, drop: false), .fps25)
        XCTAssertEqual(FrameRate.classify(measuredFPS: 29.97, drop: false), .fps2997)
        XCTAssertEqual(FrameRate.classify(measuredFPS: 29.97, drop: true), .fps2997df)
        XCTAssertEqual(FrameRate.classify(measuredFPS: 30.0, drop: false), .fps30)
        XCTAssertNil(FrameRate.classify(measuredFPS: 50, drop: false))
    }
}

final class LTCTests: XCTestCase {
    func testWordRoundTrip() {
        let frame = LTCFrame(timecode: Timecode(hours: 23, minutes: 59, seconds: 58, frames: 24),
                             dropFrame: true, colorFrame: true, userBits: 0x1234_ABCD)
        for nominal in [24, 25, 30] {
            let bits = frame.dataBits(nominalRate: nominal)
            XCTAssertEqual((bits.nonzeroBitCount + LTCFrame.syncWord.nonzeroBitCount) % 2, 0)
            let correction = UInt64(1) << UInt64(nominal == 25 ? 59 : 27)
            XCTAssertEqual(LTCFrame(dataBits: bits & ~correction), frame)
        }
        XCTAssertEqual(frame.userBitsString, "1234ABCD")
    }

    func testRejectsInvalidBCD() {
        XCTAssertNil(LTCFrame(dataBits: 0xF))
    }

    private func roundTrip(rate: FrameRate, sampleRate: Double, gain: Float,
                           file: StaticString = #filePath, line: UInt = #line) {
        var encoder = LTCEncoder(sampleRate: sampleRate)
        var decoder = LTCDecoder(sampleRate: sampleRate)
        var frameNumber = Timecode(hours: 0, minutes: 59, seconds: 58, frames: 0).frameNumber(rate: rate)
        var sent: [Timecode] = []
        var received: [LTCDecodedFrame] = []
        let block = 512
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: block)
        defer { buffer.deallocate() }

        for _ in 0..<Int(sampleRate * 5) / block {
            encoder.render(into: buffer, count: block) { _ in
                let tc = Timecode(frameNumber: frameNumber, rate: rate)
                frameNumber += 1
                sent.append(tc)
                return (LTCFrame(timecode: tc, dropFrame: rate.isDrop, userBits: 0xCAB1E), rate)
            }
            for i in 0..<block { buffer[i] *= gain }
            decoder.process(buffer, count: block) { received.append($0) }
        }

        XCTAssertGreaterThan(received.count, Int(rate.real * 5) - 4, file: file, line: line)
        guard let first = received.first, let start = sent.firstIndex(of: first.frame.timecode) else {
            return XCTFail("nothing decoded at \(rate) / \(sampleRate)", file: file, line: line)
        }
        let expectedLength = sampleRate / rate.real
        for (offset, decoded) in received.enumerated() {
            XCTAssertEqual(decoded.frame.timecode, sent[start + offset], file: file, line: line)
            XCTAssertEqual(decoded.frame.dropFrame, rate.isDrop, file: file, line: line)
            XCTAssertEqual(decoded.frame.userBits, 0xCAB1E, file: file, line: line)
            if offset > 0 {
                XCTAssertEqual(decoded.samplesPerFrame, expectedLength, accuracy: 1.0, file: file, line: line)
            }
        }
        // The average word length has to be good enough to tell 30 from 29.97.
        if received.count > 10, let last = received.last {
            let measured = Double(received.count - 1) * sampleRate / (last.endSample - first.endSample)
            XCTAssertEqual(measured, rate.real, accuracy: rate.real * 0.0002, file: file, line: line)
            XCTAssertEqual(FrameRate.classify(measuredFPS: measured, drop: rate.isDrop), rate, file: file, line: line)
        }
    }

    func testEncodeDecodeAllRates() {
        for rate in FrameRate.allCases {
            for sampleRate in [44_100.0, 48_000.0, 96_000.0] {
                roundTrip(rate: rate, sampleRate: sampleRate, gain: 0.5)
            }
        }
    }

    func testDecodesQuietAndInvertedSignal() {
        roundTrip(rate: .fps25, sampleRate: 48_000, gain: 0.01)
        roundTrip(rate: .fps2997df, sampleRate: 48_000, gain: -0.8)
    }

    func testEncoderGoesSilentWithoutFrames() {
        var encoder = LTCEncoder(sampleRate: 48_000)
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: 4800)
        defer { buffer.deallocate() }
        encoder.render(into: buffer, count: 4800) { _ in nil }
        XCTAssertEqual((0..<4800).map { abs(buffer[$0]) }.max(), 0)
    }

    func testDecoderIgnoresNoise() {
        var decoder = LTCDecoder(sampleRate: 48_000)
        var generator = SignalGenerator()
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: 48_000)
        defer { buffer.deallocate() }
        generator.render(into: buffer, count: 48_000, waveform: .white, frequency: 0, sampleRate: 48_000)
        var frames = 0
        decoder.process(buffer, count: 48_000) { _ in frames += 1 }
        XCTAssertEqual(frames, 0)
    }
}

final class MTCTests: XCTestCase {
    func testQuarterFrameStream() {
        for rate in [FrameRate.fps24, .fps25, .fps2997df, .fps30] {
            var decoder = MTCDecoder()
            var results: [Timecode] = []
            let start = Timecode(hours: 21, minutes: 59, seconds: 58, frames: 0).frameNumber(rate: rate)
            var latched = Timecode.zero
            for quarter in 0..<400 {
                let piece = quarter & 7
                if piece == 0 { latched = Timecode(frameNumber: start + quarter / 4, rate: rate) }
                let data = MTC.quarterFrameData(piece: piece, timecode: latched, rateCode: rate.mtcRateCode)
                if let result = decoder.quarterFrame(data) {
                    XCTAssertEqual(result.rate, rate)
                    results.append(result.timecode)
                    // Piece 7 ends the second frame of a set, piece 3 the first.
                    let expected = start + (quarter + 1) / 4
                    XCTAssertEqual(result.timecode.frameNumber(rate: rate), expected, "\(rate) quarter \(quarter)")
                }
            }
            XCTAssertGreaterThan(results.count, 95)
        }
    }

    func testOutOfOrderPiecesAreDropped() {
        var decoder = MTCDecoder()
        let tc = Timecode(hours: 1, minutes: 2, seconds: 3, frames: 4)
        for piece in [0, 1, 2, 4, 5, 6, 7] {
            XCTAssertNil(decoder.quarterFrame(MTC.quarterFrameData(piece: piece, timecode: tc, rateCode: 1)))
        }
    }

    func testFullFrame() {
        let tc = Timecode(hours: 23, minutes: 59, seconds: 58, frames: 24)
        let message = MTC.fullFrameMessage(timecode: tc, rateCode: 1)
        XCTAssertEqual(message, [0xF0, 0x7F, 0x7F, 0x01, 0x01, 0x37, 59, 58, 24, 0xF7])
        let parsed = MTC.parseFullFrame(message)
        XCTAssertEqual(parsed?.timecode, tc)
        XCTAssertEqual(parsed?.rateCode, 1)
        XCTAssertEqual(MIDIText.describe(message), "MTC Full Frame  23:59:58:24  25 fps")
    }
}

final class OSCTests: XCTestCase {
    func testKnownEncoding() {
        let data = OSCCodec.encode(OSCMessage(address: "/ch/01/mix/fader", arguments: [.float(0.75)]))
        var expected = Array("/ch/01/mix/fader".utf8) + [0, 0, 0, 0]
        expected += Array(",f".utf8) + [0, 0]
        expected += [0x3F, 0x40, 0x00, 0x00]
        XCTAssertEqual([UInt8](data), expected)
    }

    func testRoundTrip() throws {
        let message = OSCMessage(address: "/test", arguments: [
            .int(-5), .float(0.5), .string("hello"), .blob(Data([1, 2, 3])), .bool(true), .bool(false),
            .null, .impulse, .double(1.25), .int64(-9_000_000_000), .timetag(42),
        ])
        XCTAssertEqual(try OSCCodec.decode(OSCCodec.encode(message)), [message])
        XCTAssertEqual(message.firstNumber, -5)
    }

    func testAddressOnly() throws {
        XCTAssertEqual(try OSCCodec.decode(Data(Array("/go".utf8) + [0])), [OSCMessage(address: "/go")])
    }

    func testBundle() throws {
        let a = OSCCodec.encode(OSCMessage(address: "/a", arguments: [.int(1)]))
        let b = OSCCodec.encode(OSCMessage(address: "/b", arguments: [.string("x")]))
        var bundle = Data(Array("#bundle".utf8) + [0]) + Data(repeating: 0, count: 8)
        for element in [a, b] {
            withUnsafeBytes(of: UInt32(element.count).bigEndian) { bundle.append(contentsOf: $0) }
            bundle.append(element)
        }
        XCTAssertEqual(try OSCCodec.decode(bundle).map(\.address), ["/a", "/b"])
    }

    func testMalformedInputThrows() {
        XCTAssertThrowsError(try OSCCodec.decode(Data([1, 2, 3])))
        XCTAssertThrowsError(try OSCCodec.decode(Data(Array("/a".utf8) + [0, 0] + Array(",i".utf8) + [0, 0, 1])))
        XCTAssertThrowsError(try OSCCodec.decode(Data()))
    }
}

final class MIDITests: XCTestCase {
    private func roundTrip(_ bytes: [UInt8], file: StaticString = #filePath, line: UInt = #line) {
        var parser = UMPParser()
        var out: [[UInt8]] = []
        parser.parse(UMP.words(fromMIDI1: bytes)) { out.append($0) }
        XCTAssertEqual(out, [bytes], file: file, line: line)
    }

    func testUMPRoundTrip() {
        roundTrip([0x90, 60, 100])
        roundTrip([0x8F, 127, 0])
        roundTrip([0xB3, 7, 127])
        roundTrip([0xC0, 5])
        roundTrip([0xE1, 0x00, 0x40])
        roundTrip([0xF1, 0x35])
        roundTrip([0xF2, 0x10, 0x20])
        roundTrip([0xF8])
        roundTrip([0xF0, 0x7E, 0xF7])
        roundTrip(MTC.fullFrameMessage(timecode: Timecode(hours: 1, minutes: 2, seconds: 3, frames: 4), rateCode: 3))
        roundTrip([0xF0] + (0..<40).map { UInt8($0) } + [0xF7])
    }

    func testNoteOnWord() {
        XCTAssertEqual(UMP.words(fromMIDI1: [0x91, 60, 100]), [0x2091_3C64])
    }

    func testDescriptions() {
        XCTAssertEqual(MIDIText.describe([0x90, 60, 100]), "Note On   ch 1  C3 (60)  vel 100")
        XCTAssertEqual(MIDIText.describe([0xB1, 7, 99]), "Control Change  ch 2  CC 7 = 99")
        XCTAssertEqual(MIDIText.describe([0xE0, 0, 0x40]), "Pitch Bend  ch 1  0")
        XCTAssertEqual(MIDIText.describe([0xF0, 0x7F, 0x7F, 0x06, 0x02, 0xF7]), "MMC Play  device all")
        XCTAssertEqual(MIDIText.describe([0xF0, 0x7F, 0x01, 0x02, 0x01, 0x01, 0x31, 0x32, 0xF7]),
                       "MSC GO  cue 12  device 1  format 01")
    }
}

final class SignalTests: XCTestCase {
    /// The level that is set is the peak level, for every waveform: a peak meter reads the
    /// same for all three, and none of them goes over full scale.
    func testPeakIsFullScaleForEveryWaveform() {
        let count = 96_000
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: count)
        defer { buffer.deallocate() }
        for waveform in Waveform.allCases {
            var generator = SignalGenerator()
            generator.render(into: buffer, count: count, waveform: waveform, frequency: 1000, sampleRate: 48_000)
            let peak = (0..<count).reduce(Float(0)) { max($0, abs(buffer[$1])) }
            XCTAssertLessThanOrEqual(peak, 1, "\(waveform)")
            XCTAssertEqual(Decibels.fromLinear(peak), 0, accuracy: 0.1, "\(waveform)")
        }
    }

    func testAverageLevelBelowPeak() {
        let count = 480_000
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: count)
        defer { buffer.deallocate() }
        // Sine 3 dB, white noise 4.8 dB, pink noise 12 dB below the peak.
        let expected: [Waveform: Float] = [.sine: -3.01, .white: -4.77, .pink: -12.04]
        for waveform in Waveform.allCases {
            var generator = SignalGenerator()
            generator.render(into: buffer, count: count, waveform: waveform, frequency: 1000, sampleRate: 48_000)
            let rms = ((0..<count).reduce(Float(0)) { $0 + buffer[$1] * buffer[$1] } / Float(count)).squareRoot()
            XCTAssertEqual(Decibels.fromLinear(rms), expected[waveform]!, accuracy: 0.4, "\(waveform)")
        }
    }

    /// Holding the rare high sample at the peak must stay rare, or the noise is no longer pink.
    func testPinkNoiseIsRarelyHeldAtThePeak() {
        let count = 480_000
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: count)
        defer { buffer.deallocate() }
        var generator = SignalGenerator()
        generator.render(into: buffer, count: count, waveform: .pink, frequency: 0, sampleRate: 48_000)
        let held = (0..<count).filter { abs(buffer[$0]) >= 1 }.count
        XCTAssertGreaterThan(held, 0)
        XCTAssertLessThan(Double(held) / Double(count), 0.001)
        print("pink noise: \(held) of \(count) samples held at the peak")
    }

    func testDecibels() {
        XCTAssertEqual(Decibels.toLinear(-20), 0.1, accuracy: 1e-9)
        XCTAssertEqual(Decibels.fromLinear(0.5), -6.02, accuracy: 0.01)
        XCTAssertEqual(Decibels.fromLinear(0), -120)
    }

    func testMeterShowsFaintestSignal() {
        XCTAssertEqual(Decibels.meter(0), Decibels.silence)
        XCTAssertEqual(Decibels.meter(0.5), -6.02, accuracy: 0.01)
        // One LSB of a 24-bit word, and something far below it, both still register.
        XCTAssertEqual(Decibels.meter(1 / 8_388_608), -138.5, accuracy: 0.1)
        XCTAssertEqual(Decibels.meter(1e-12), Decibels.meterFloor)
        XCTAssertGreaterThan(Decibels.meter(1e-12), Decibels.silence)
    }

    // MARK: Monitor bus

    func testMonitorBusPassesAudioThrough() {
        let bus = MonitorBus(inRate: 48_000, outRate: 48_000, cushion: 0)
        let input = (0..<512).map { Float($0) }
        var output = [Float](repeating: -1, count: 512)
        XCTAssertFalse(bus.read(into: &output, count: 512))
        XCTAssertEqual(output, [Float](repeating: 0, count: 512))
        bus.write(input, count: 512)
        XCTAssertTrue(bus.read(into: &output, count: 512))
        XCTAssertEqual(output, input)
        XCTAssertFalse(bus.read(into: &output, count: 512))
    }

    func testMonitorBusWaitsForCushionAndRecovers() {
        let bus = MonitorBus(inRate: 48_000, outRate: 48_000, cushion: 1024)
        let block = [Float](repeating: 0.5, count: 512)
        var output = [Float](repeating: 0, count: 512)
        bus.write(block, count: 512)
        XCTAssertFalse(bus.read(into: &output, count: 512), "cushion not reached yet")
        bus.write(block, count: 512)
        bus.write(block, count: 512)
        XCTAssertTrue(bus.read(into: &output, count: 512))
        XCTAssertEqual(output[0], 0.5)
        XCTAssertTrue(bus.read(into: &output, count: 512))
        XCTAssertTrue(bus.read(into: &output, count: 512))
        XCTAssertFalse(bus.read(into: &output, count: 512), "ran dry")
        XCTAssertEqual(output[0], 0)
    }

    func testMonitorBusDropsOldAudioWhenFull() {
        let bus = MonitorBus(inRate: 48_000, outRate: 48_000, cushion: 0)
        // Far more than the buffer holds: the newest audio must survive.
        for block in 0..<400 {
            bus.write([Float](repeating: Float(block), count: 512), count: 512)
        }
        var output = [Float](repeating: 0, count: 512)
        XCTAssertTrue(bus.read(into: &output, count: 512))
        XCTAssertGreaterThan(output[0], 200)
    }

    func testMonitorBusResamples() {
        // 1 kHz recorded at 44.1 kHz must still be 1 kHz when played at 48 kHz.
        let bus = MonitorBus(inRate: 44_100, outRate: 48_000, cushion: 0)
        let input = (0..<44_100).map { Float(sin(2 * Double.pi * 1000 * Double($0) / 44_100)) }
        bus.write(input, count: input.count)
        var output = [Float](repeating: 0, count: 24_000)
        XCTAssertTrue(bus.read(into: &output, count: output.count))
        var crossings = 0
        for index in 1..<output.count where output[index - 1] < 0 && output[index] >= 0 { crossings += 1 }
        // Half a second of 1 kHz.
        XCTAssertEqual(Double(crossings), 500, accuracy: 2)
        XCTAssertEqual(output.map { abs($0) }.max() ?? 0, 1, accuracy: 0.02)
    }
}

final class LightingTests: XCTestCase {
    func testArtDmxBytes() {
        let packet = [UInt8](ArtNet.dmx(universe: 0x0123, sequence: 7, data: [255, 128, 1]))
        XCTAssertEqual(Array(packet[0..<8]), Array("Art-Net".utf8) + [0])
        // Opcode 0x5000 low byte first, version 14, sequence, physical, universe low and high, length 4.
        XCTAssertEqual(Array(packet[8..<18]), [0x00, 0x50, 0, 14, 7, 0, 0x23, 0x01, 0, 4])
        // An odd count is padded to an even one.
        XCTAssertEqual(Array(packet[18...]), [255, 128, 1, 0])
    }

    func testArtDmxRoundTrip() {
        let levels = (0..<512).map { UInt8(truncatingIfNeeded: $0 * 7) }
        for universe in [0, 1, 15, 16, 255, 256, 32_767] {
            XCTAssertEqual(ArtNet.parse(ArtNet.dmx(universe: universe, sequence: 200, data: levels)),
                           .dmx(universe: universe, sequence: 200, data: levels))
        }
        XCTAssertEqual(ArtNet.addressText(0x0123), "1:2:3")
    }

    func testArtTimecode() {
        let timecode = Timecode(hours: 10, minutes: 20, seconds: 30, frames: 12)
        let packet = [UInt8](ArtNet.timecode(timecode, rateCode: 1))
        XCTAssertEqual(packet.count, 19)
        XCTAssertEqual(Array(packet[8..<19]), [0x00, 0x97, 0, 14, 0, 0, 12, 30, 20, 10, 1])
        XCTAssertEqual(ArtNet.parse(Data(packet)), .timecode(timecode, rateCode: 1))
    }

    func testArtNetRejectsOtherData() {
        XCTAssertNil(ArtNet.parse(Data("hello there, this is not it".utf8)))
        XCTAssertNil(ArtNet.parse(Data(Array("Art-Net".utf8) + [0, 0x00, 0x50, 0, 14, 0, 0, 0, 0, 2, 0])))
        XCTAssertEqual(ArtNet.parse(Data(Array("Art-Net".utf8) + [0, 0x00, 0x20, 0, 14, 0, 0])), .poll)
    }

    func testSACNLayout() {
        let cid = (1...16).map { UInt8($0) }
        let levels = [UInt8](repeating: 9, count: 512)
        let packet = [UInt8](SACN.data(universe: 258, sequence: 5, sourceName: "CableCheck", cid: cid, data: levels))
        XCTAssertEqual(packet.count, 638)
        XCTAssertEqual(Array(packet[0..<4]), [0x00, 0x10, 0x00, 0x00])
        XCTAssertEqual(Array(packet[4..<16]), Array("ASC-E1.17".utf8) + [0, 0, 0])
        // Each layer states how many bytes follow from its own start: 622, 600 and 523.
        XCTAssertEqual(Array(packet[16..<18]), [0x72, 0x6E])
        XCTAssertEqual(Array(packet[38..<40]), [0x72, 0x58])
        XCTAssertEqual(Array(packet[115..<117]), [0x72, 0x0B])
        XCTAssertEqual(Array(packet[22..<38]), cid)
        XCTAssertEqual(packet[108], 100)
        XCTAssertEqual(Array(packet[113..<115]), [1, 2])
        XCTAssertEqual(Array(packet[117..<126]), [0x02, 0xA1, 0, 0, 0, 1, 0x02, 0x01, 0])
        XCTAssertEqual(SACN.multicastGroup(universe: 258), "239.255.1.2")
    }

    func testSACNRoundTrip() {
        let levels = (0..<512).map { UInt8(truncatingIfNeeded: $0) }
        let data = SACN.data(universe: 63_999, sequence: 77, priority: 150, sourceName: "Desk A",
                             cid: [1, 2, 3], data: levels, terminated: true)
        let packet = SACN.parse(data)
        XCTAssertEqual(packet?.universe, 63_999)
        XCTAssertEqual(packet?.sequence, 77)
        XCTAssertEqual(packet?.priority, 150)
        XCTAssertEqual(packet?.sourceName, "Desk A")
        XCTAssertEqual(packet?.startCode, 0)
        XCTAssertEqual(packet?.data, levels)
        XCTAssertEqual(packet?.terminated, true)
        XCTAssertEqual(packet?.preview, false)
        XCTAssertNil(SACN.parse(ArtNet.dmx(universe: 1, sequence: 1, data: levels)))
        XCTAssertNil(ArtNet.parse(data))
    }

    func testUniverseList() {
        XCTAssertEqual(UniverseList.parse("1-4, 8 12-10", range: 1...63_999), [1, 2, 3, 4, 8, 10, 11, 12])
        XCTAssertEqual(UniverseList.parse("0, 3, abc, 70000", range: 1...63_999), [3])
        XCTAssertEqual(UniverseList.parse("1-1000", range: 1...63_999).count, 256)
        XCTAssertEqual(UniverseList.text([1, 2, 3, 4, 8, 10, 11, 12]), "1-4, 8, 10-12")
        XCTAssertEqual(UniverseList.text([]), "")
    }
}

final class FramingTests: XCTestCase {
    func testSLIPEscapes() {
        let packet = Data([0x01, 0xC0, 0x02, 0xDB, 0x03])
        XCTAssertEqual([UInt8](StreamFraming.slip.encode(packet)), [0xC0, 0x01, 0xDB, 0xDC, 0x02, 0xDB, 0xDD, 0x03, 0xC0])
    }

    func testRoundTripInAnyChunking() {
        let packets = [Data([0xC0, 0xDB, 0xC0]), Data("/cue/1/start".utf8), Data([UInt8](repeating: 0xDB, count: 300)), Data([7])]
        for framing in StreamFraming.allCases {
            let stream = packets.reduce(Data()) { $0 + framing.encode($1) }
            for chunk in [1, 2, 3, 7, 64, stream.count] {
                var decoder = StreamFraming.Decoder(framing)
                var result: [Data] = []
                var offset = 0
                while offset < stream.count {
                    let end = min(stream.count, offset + chunk)
                    result += decoder.feed(stream.subdata(in: offset..<end))
                    offset = end
                }
                XCTAssertEqual(result, packets, "\(framing) in chunks of \(chunk)")
                XCTAssertFalse(decoder.lostSync)
            }
        }
    }

    func testOSCThroughBothFramings() throws {
        let message = OSCMessage(address: "/fader/1", arguments: [.float(0.5)])
        for framing in StreamFraming.allCases {
            var decoder = StreamFraming.Decoder(framing)
            let packets = decoder.feed(framing.encode(OSCCodec.encode(message)))
            XCTAssertEqual(packets.count, 1)
            XCTAssertEqual(try OSCCodec.decode(packets[0]), [message])
        }
    }

    func testLengthPrefixRefusesNonsense() {
        var decoder = StreamFraming.Decoder(.lengthPrefix)
        // Plain text read as a size would be far too large.
        XCTAssertEqual(decoder.feed(Data("GET / HTTP/1.1".utf8)), [])
        XCTAssertTrue(decoder.lostSync)
        XCTAssertEqual(decoder.feed(StreamFraming.lengthPrefix.encode(Data([1, 2, 3]))), [Data([1, 2, 3])])
    }

    func testHex() {
        XCTAssertEqual(RawText.bytes(hex: "48 65 6c"), [0x48, 0x65, 0x6C])
        XCTAssertEqual(RawText.bytes(hex: "0x48, 0x65,0x6C"), [0x48, 0x65, 0x6C])
        XCTAssertEqual(RawText.bytes(hex: "48656C"), [0x48, 0x65, 0x6C])
        XCTAssertEqual(RawText.bytes(hex: "1 2 A"), [1, 2, 10])
        XCTAssertEqual(RawText.bytes(hex: ""), [])
        XCTAssertNil(RawText.bytes(hex: "48 6g"))
        XCTAssertNil(RawText.bytes(hex: "hello"))
    }

    func testTextEscapes() {
        XCTAssertEqual(RawText.bytes(text: "PWR ON\\r\\n"), Array("PWR ON".utf8) + [0x0D, 0x0A])
        XCTAssertEqual(RawText.bytes(text: "\\x02A\\x03\\0\\t\\\\"), [0x02, 0x41, 0x03, 0x00, 0x09, 0x5C])
        XCTAssertEqual(RawText.bytes(text: "50\\q \\xZ1 \\"), Array("50\\q \\xZ1 \\".utf8))
        XCTAssertEqual(RawText.bytes(text: "ä"), [0xC3, 0xA4])
        XCTAssertEqual(RawText.printable(Array("OK\r\n".utf8) + [0x00, 0xFF, 0x5C]), "OK\\r\\n\\x00\\xFF\\\\")
        let bytes: [UInt8] = Array(0...255)
        XCTAssertEqual(RawText.bytes(text: RawText.printable(bytes)), bytes)
    }
}

final class ShowControlTests: XCTestCase {
    func testMSC() {
        XCTAssertEqual(ShowControl.msc(.go, device: 1, format: 0x01, cue: "12"),
                       [0xF0, 0x7F, 0x01, 0x02, 0x01, 0x01, 0x31, 0x32, 0xF7])
        XCTAssertEqual(ShowControl.msc(.go, device: 0x7F, format: 0x7F, cue: "12.5", list: "3"),
                       [0xF0, 0x7F, 0x7F, 0x02, 0x7F, 0x01, 0x31, 0x32, 0x2E, 0x35, 0x00, 0x33, 0xF7])
        XCTAssertEqual(ShowControl.msc(.go, device: 0, format: 1), [0xF0, 0x7F, 0x00, 0x02, 0x01, 0x01, 0xF7])
        // A list without a cue cannot be expressed, and ALL OFF carries no cue.
        XCTAssertEqual(ShowControl.msc(.stop, device: 0, format: 1, cue: "", list: "3"), [0xF0, 0x7F, 0x00, 0x02, 0x01, 0x02, 0xF7])
        XCTAssertEqual(ShowControl.msc(.allOff, device: 0, format: 1, cue: "9"), [0xF0, 0x7F, 0x00, 0x02, 0x01, 0x08, 0xF7])
        XCTAssertEqual(ShowControl.cleanCue("Q 12.5a"), "12.5")
    }

    func testBuiltMessagesReadBackInTheLog() {
        XCTAssertEqual(MIDIText.describe(ShowControl.msc(.go, device: 1, format: 0x01, cue: "12")),
                       "MSC GO  cue 12  device 1  format 01")
        XCTAssertEqual(MIDIText.describe(ShowControl.msc(.resume, device: 0x7F, format: 0x7F, cue: "4.5", list: "2")),
                       "MSC RESUME  cue 4.5 / 2  device all  format 7F")
        XCTAssertEqual(MIDIText.describe(ShowControl.mmc(.play, device: 0x7F)), "MMC Play  device all")
        XCTAssertEqual(MIDIText.describe(ShowControl.mmc(.record, device: 3)), "MMC Record Strobe  device 3")
    }

    func testTempoMeter() {
        var meter = TempoMeter()
        var time = 10.0
        let interval = 60.0 / 120 / 24
        for index in 0..<24 {
            meter.clock(at: time)
            XCTAssertNil(meter.bpm, "after \(index + 1) clocks")
            time += interval
        }
        for index in 0..<200 {
            // One millisecond of jitter, as on a busy USB port.
            meter.clock(at: time + (index % 2 == 0 ? 0.001 : -0.001))
            time += interval
        }
        XCTAssertEqual(meter.bpm ?? 0, 120, accuracy: 0.3)
        XCTAssertTrue(meter.isRunning(at: time))
        XCTAssertFalse(meter.isRunning(at: time + 1))
    }

    func testTempoMeterFollowsChangeAndRestart() {
        var meter = TempoMeter()
        var time = 0.0
        for _ in 0..<120 {
            meter.clock(at: time)
            time += 60.0 / 100 / 24
        }
        XCTAssertEqual(meter.bpm ?? 0, 100, accuracy: 0.01)
        // Two beats at the new tempo are enough.
        for _ in 0..<48 {
            meter.clock(at: time)
            time += 60.0 / 140 / 24
        }
        XCTAssertEqual(meter.bpm ?? 0, 140, accuracy: 0.5)
        // After a pause the old tempo is forgotten.
        time += 2
        meter.clock(at: time)
        XCTAssertNil(meter.bpm)
    }
}

// MARK: - PTP

/// Packets built by hand from the layouts in IEEE 1588, not with code from the package.
private enum PTPPacket {
    static let masterA: [UInt8] = [0x00, 0x1D, 0xC1, 0xFF, 0xFE, 0x0A, 0x0B, 0x0C]
    static let masterB: [UInt8] = [0x00, 0x0B, 0x72, 0xFF, 0xFE, 0x01, 0x02, 0x03]
    static let slave: [UInt8] = [0x00, 0x1D, 0xC1, 0xFF, 0xFE, 0x44, 0x55, 0x66]

    static func header(type: UInt8, domain: UInt8, flags: [UInt8], clock: [UInt8], port: UInt16, sequence: UInt16,
                       log: Int8, bodyLength: Int, transport: UInt8) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 34)
        bytes[0] = transport << 4 | type
        bytes[1] = 2
        bytes[2] = UInt8((34 + bodyLength) >> 8)
        bytes[3] = UInt8((34 + bodyLength) & 0xFF)
        bytes[4] = domain
        bytes[6] = flags[0]
        bytes[7] = flags[1]
        bytes.replaceSubrange(20..<28, with: clock)
        bytes[28] = UInt8(port >> 8)
        bytes[29] = UInt8(port & 0xFF)
        bytes[30] = UInt8(sequence >> 8)
        bytes[31] = UInt8(sequence & 0xFF)
        bytes[33] = UInt8(bitPattern: log)
        return bytes
    }

    static func time(_ seconds: UInt64, _ nanoseconds: UInt32) -> [UInt8] {
        (0..<6).map { UInt8(truncatingIfNeeded: seconds >> UInt64(8 * (5 - $0))) }
            + (0..<4).map { UInt8(truncatingIfNeeded: nanoseconds >> UInt32(8 * (3 - $0))) }
    }

    static func sync(clock: [UInt8] = masterA, domain: UInt8 = 0, sequence: UInt16, twoStep: Bool = true,
                     log: Int8 = -3, seconds: UInt64 = 0, transport: UInt8 = 0) -> Data {
        Data(header(type: 0x0, domain: domain, flags: [twoStep ? 0x02 : 0, 0], clock: clock, port: 1, sequence: sequence,
                    log: log, bodyLength: 10, transport: transport) + time(seconds, 0))
    }

    static func followUp(clock: [UInt8] = masterA, domain: UInt8 = 0, sequence: UInt16, log: Int8 = -3,
                         seconds: UInt64, nanoseconds: UInt32 = 0) -> Data {
        Data(header(type: 0x8, domain: domain, flags: [0, 0], clock: clock, port: 1, sequence: sequence,
                    log: log, bodyLength: 10, transport: 0) + time(seconds, nanoseconds))
    }

    static func announce(clock: [UInt8] = masterA, domain: UInt8 = 0, sequence: UInt16, grandmaster: [UInt8] = masterA,
                         priority1: UInt8 = 128, clockClass: UInt8 = 6, accuracy: UInt8 = 0x21, priority2: UInt8 = 127,
                         steps: UInt16 = 0, timeSource: UInt8 = 0x20, utcOffset: Int16 = 37, flags: UInt8 = 0x3C) -> Data {
        var body = time(0, 0)
        body += [UInt8(truncatingIfNeeded: utcOffset >> 8), UInt8(truncatingIfNeeded: utcOffset), 0]
        body += [priority1, clockClass, accuracy, 0x4E, 0x5D, priority2]
        body += grandmaster
        body += [UInt8(steps >> 8), UInt8(steps & 0xFF), timeSource]
        return Data(header(type: 0xB, domain: domain, flags: [0, flags], clock: clock, port: 1, sequence: sequence,
                           log: 1, bodyLength: body.count, transport: 0) + body)
    }

    static func delayRequest(clock: [UInt8] = slave, sequence: UInt16) -> Data {
        Data(header(type: 0x1, domain: 0, flags: [0, 0], clock: clock, port: 1, sequence: sequence,
                    log: 0x7F, bodyLength: 10, transport: 0) + time(0, 0))
    }

    /// A PTP message as it travels over UDP and IPv4 in an Ethernet frame.
    static func udpFrame(_ message: Data, port: UInt16, tagged: Bool = false, options: Int = 0,
                         fragment: UInt16 = 0x4000, proto: UInt8 = 17, padding: Int = 0) -> Data {
        var frame: [UInt8] = [0x01, 0x00, 0x5E, 0x00, 0x01, 0x81, 0x00, 0x1D, 0xC1, 0x0A, 0x0B, 0x0C]
        if tagged { frame += [0x81, 0x00, 0x00, 0x02] }
        frame += [0x08, 0x00]
        let headerLength = 20 + options
        let total = headerLength + 8 + message.count
        var ip = [UInt8](repeating: 0, count: headerLength)
        ip[0] = 0x40 | UInt8(headerLength / 4)
        ip[2] = UInt8(total >> 8)
        ip[3] = UInt8(total & 0xFF)
        ip[6] = UInt8(fragment >> 8)
        ip[7] = UInt8(fragment & 0xFF)
        ip[8] = 1
        ip[9] = proto
        ip.replaceSubrange(12..<20, with: [192, 168, 1, 20, 224, 0, 1, 129])
        let length = 8 + message.count
        let udp: [UInt8] = [0x01, 0x3F, UInt8(port >> 8), UInt8(port & 0xFF), UInt8(length >> 8), UInt8(length & 0xFF), 0, 0]
        return Data(frame + ip + udp + message + [UInt8](repeating: 0, count: padding))
    }

    /// Version 1, as Dante sends it.
    static func syncVersion1(sequence: UInt16, control: UInt8 = 0, length: Int = 124) -> Data {
        var bytes = [UInt8](repeating: 0, count: length)
        bytes[1] = 1
        bytes[3] = 1
        bytes.replaceSubrange(4..<9, with: Array("_DFLT".utf8))
        bytes[20] = 1
        bytes.replaceSubrange(22..<28, with: [0x00, 0x1D, 0xC1, 0x12, 0x34, 0x56])
        bytes[29] = 1
        bytes[30] = UInt8(sequence >> 8)
        bytes[31] = UInt8(sequence & 0xFF)
        bytes[32] = control
        bytes[35] = 0x08
        guard length >= 124 else { return Data(bytes) }
        bytes.replaceSubrange(40..<48, with: [0, 0, 0x0E, 0x10, 0x1D, 0xCD, 0x65, 0x00])
        bytes[51] = 37
        bytes.replaceSubrange(54..<60, with: [0x00, 0x1D, 0xC1, 0xAA, 0xBB, 0xCC])
        bytes[67] = 4
        bytes.replaceSubrange(68..<72, with: Array("DFLT".utf8))
        bytes[77] = 1
        bytes[83] = UInt8(bitPattern: -2)
        bytes[91] = 1
        return Data(bytes)
    }
}

final class PTPTests: XCTestCase {
    func testAnnounceOfVersion2() throws {
        let message = try XCTUnwrap(PTP.parse(PTPPacket.announce(sequence: 9)))
        XCTAssertEqual(message.version, 2)
        XCTAssertEqual(message.type, .announce)
        XCTAssertEqual(message.domain, "0")
        XCTAssertEqual(message.clock, "00-1D-C1-FF-FE-0A-0B-0C")
        XCTAssertEqual(message.port, 1)
        XCTAssertEqual(message.sequence, 9)
        XCTAssertEqual(message.logInterval, 1)
        XCTAssertFalse(message.gPTP)
        XCTAssertTrue(message.ptpTimescale)
        XCTAssertTrue(message.utcOffsetValid)
        XCTAssertTrue(message.timeTraceable)
        XCTAssertTrue(message.frequencyTraceable)
        let grandmaster = try XCTUnwrap(message.grandmaster)
        XCTAssertEqual(grandmaster.identity, "00-1D-C1-FF-FE-0A-0B-0C")
        XCTAssertEqual(grandmaster.priority1, 128)
        XCTAssertEqual(grandmaster.priority2, 127)
        XCTAssertEqual(grandmaster.clockClass, 6)
        XCTAssertEqual(grandmaster.accuracy, 0x21)
        XCTAssertEqual(grandmaster.timeSource, 0x20)
        XCTAssertEqual(grandmaster.stepsRemoved, 0)
        XCTAssertEqual(grandmaster.utcOffset, 37)
        XCTAssertEqual(PTP.qualityText(grandmaster),
                       "priority 128/127, class 6 (locked to a primary reference), accuracy within 100 ns, GPS, 0 steps away")
    }

    func testSyncAndFollowUpOfVersion2() throws {
        let sync = try XCTUnwrap(PTP.parse(PTPPacket.sync(domain: 127, sequence: 0xFFFE)))
        XCTAssertEqual(sync.type, .sync)
        XCTAssertEqual(sync.domain, "127")
        XCTAssertEqual(sync.sequence, 0xFFFE)
        XCTAssertTrue(sync.twoStep)
        XCTAssertEqual(sync.logInterval, -3)
        XCTAssertNil(sync.grandmaster)

        let followUp = try XCTUnwrap(PTP.parse(PTPPacket.followUp(sequence: 4, seconds: 0x0001_0000_0002, nanoseconds: 999_999_999)))
        XCTAssertEqual(followUp.type, .followUp)
        XCTAssertEqual(followUp.timestamp, PTP.Timestamp(seconds: 0x0001_0000_0002, nanoseconds: 999_999_999))

        let oneStep = try XCTUnwrap(PTP.parse(PTPPacket.sync(sequence: 1, twoStep: false, seconds: 1_800_000_000)))
        XCTAssertFalse(oneStep.twoStep)
        XCTAssertEqual(oneStep.timestamp?.seconds, 1_800_000_000)

        // 0x7F stands for "no interval", as in a delay request.
        let request = try XCTUnwrap(PTP.parse(PTPPacket.delayRequest(sequence: 3)))
        XCTAssertEqual(request.type, .delayRequest)
        XCTAssertNil(request.logInterval)
    }

    func testSyncOfVersion1() throws {
        let message = try XCTUnwrap(PTP.parse(PTPPacket.syncVersion1(sequence: 513)))
        XCTAssertEqual(message.version, 1)
        XCTAssertEqual(message.type, .sync)
        XCTAssertEqual(message.domain, "_DFLT")
        XCTAssertEqual(message.clock, "00-1D-C1-12-34-56")
        XCTAssertEqual(message.port, 1)
        XCTAssertEqual(message.sequence, 513)
        XCTAssertTrue(message.twoStep)
        XCTAssertEqual(message.logInterval, -2)
        XCTAssertEqual(message.timestamp, PTP.Timestamp(seconds: 3600, nanoseconds: 500_000_000))
        let grandmaster = try XCTUnwrap(message.grandmaster)
        XCTAssertEqual(grandmaster.identity, "00-1D-C1-AA-BB-CC")
        XCTAssertEqual(grandmaster.stratum, 4)
        XCTAssertEqual(grandmaster.identifier, "DFLT")
        XCTAssertEqual(grandmaster.preferred, true)
        XCTAssertEqual(grandmaster.stepsRemoved, 1)
        XCTAssertEqual(grandmaster.utcOffset, 37)
        XCTAssertEqual(PTP.qualityText(grandmaster), "stratum 4 (default), identifier DFLT, preferred master, 1 step away")
    }

    func testOtherMessagesOfVersion1() throws {
        var followUp = [UInt8](PTPPacket.syncVersion1(sequence: 7, control: 2, length: 52))
        followUp[43] = 6
        followUp.replaceSubrange(44..<52, with: [0, 0, 0, 100, 0, 0, 0, 25])
        let message = try XCTUnwrap(PTP.parse(Data(followUp)))
        XCTAssertEqual(message.type, .followUp)
        XCTAssertEqual(message.timestamp, PTP.Timestamp(seconds: 100, nanoseconds: 25))
        XCTAssertNil(message.grandmaster)

        // A slave's delay request has the layout of a Sync, but says nothing about a grandmaster.
        let request = try XCTUnwrap(PTP.parse(PTPPacket.syncVersion1(sequence: 8, control: 1)))
        XCTAssertEqual(request.type, .delayRequest)
        XCTAssertNil(request.grandmaster)
    }

    func testEthernetFrames() throws {
        let message = PTPPacket.sync(sequence: 5, transport: 1)
        let addresses: [UInt8] = [0x01, 0x80, 0xC2, 0x00, 0x00, 0x0E, 0x00, 0x1D, 0xC1, 0x0A, 0x0B, 0x0C]
        // Padded to the shortest frame Ethernet allows.
        let plain = Data(addresses + [0x88, 0xF7] + message + [UInt8](repeating: 0, count: 2))
        let found = try XCTUnwrap(PTP.payload(ofEthernetFrame: plain))
        XCTAssertEqual(found.source, "00:1D:C1:0A:0B:0C")
        let parsed = try XCTUnwrap(PTP.parse(found.message))
        XCTAssertTrue(parsed.gPTP)
        XCTAssertEqual(parsed.type, .sync)
        XCTAssertEqual(parsed.sequence, 5)

        let tagged = Data(addresses + [0x81, 0x00, 0x00, 0x02, 0x88, 0xF7] + message)
        XCTAssertEqual(try XCTUnwrap(PTP.payload(ofEthernetFrame: tagged)).message, message)

        let other = Data(addresses + [0x08, 0x00] + message)
        XCTAssertNil(PTP.payload(ofEthernetFrame: other))
    }

    func testOtherDataIsRefused() {
        XCTAssertNil(PTP.parse(Data()))
        XCTAssertNil(PTP.parse(Data(Array("Art-Net".utf8) + [UInt8](repeating: 0, count: 40))))
        XCTAssertNil(PTP.parse(Data([UInt8](repeating: 0, count: 60))))
        // A message that says it is longer than what arrived.
        XCTAssertNil(PTP.parse(PTPPacket.announce(sequence: 1).prefix(50)))
    }

    func testPlainWords() {
        XCTAssertEqual(PTP.intervalText(log: -3), "8 per second")
        XCTAssertEqual(PTP.intervalText(log: 0), "1 per second")
        XCTAssertEqual(PTP.intervalText(log: 1), "every 2 seconds")
        XCTAssertEqual(PTP.accuracyText(0x17), "within 1 ps")
        XCTAssertEqual(PTP.accuracyText(0x20), "within 25 ns")
        XCTAssertEqual(PTP.accuracyText(0x30), "within 10 s")
        XCTAssertEqual(PTP.accuracyText(0xFE), "unknown")
        XCTAssertEqual(PTP.timeSourceText(0xA0), "internal oscillator")
        XCTAssertEqual(PTP.clockClassText(248), "default, free running")
        // 2026-12-21 00:00:37 TAI is midnight UTC with 37 leap seconds.
        let time = PTP.Timestamp(seconds: 1_797_811_237, nanoseconds: 0)
        XCTAssertEqual(PTP.timeText(time, utcOffset: nil), "2026-12-21 00:00:37 TAI")
        XCTAssertEqual(PTP.timeText(time, utcOffset: 37), "2026-12-21 00:00:00 UTC")
        XCTAssertEqual(PTP.timeText(PTP.Timestamp(seconds: 3 * 86_400 + 3723, nanoseconds: 0), utcOffset: nil),
                       "3 d 01:02:03 since its start")
        XCTAssertEqual(PTP.timeText(PTP.Timestamp(seconds: 59, nanoseconds: 0), utcOffset: 37), "00:00:59 since its start")
    }

    func testDomainsAreKeptApart() {
        let v1 = PTPDomainKey(version: 1, layer2: false, gPTP: false, domain: "_DFLT")
        let v2 = PTPDomainKey(version: 2, layer2: false, gPTP: false, domain: "0")
        let v2high = PTPDomainKey(version: 2, layer2: false, gPTP: false, domain: "127")
        let milan = PTPDomainKey(version: 2, layer2: true, gPTP: true, domain: "0")
        XCTAssertEqual([milan, v2high, v2, v1].sorted(), [v1, v2, v2high, milan])
        XCTAssertEqual(v1.label, "PTPv1 _DFLT")
        XCTAssertEqual(v2.label, "PTPv2 domain 0")
        XCTAssertEqual(milan.label, "gPTP domain 0")
        XCTAssertEqual(v2high.short, "V2 · 127")
    }
}

final class PTPMonitorTests: XCTestCase {
    /// Feeds what a version 2 master sends: Sync and Follow_Up eight times a second, Announce every two seconds.
    @discardableResult
    private func run(_ monitor: inout PTPMonitor, clock: [UInt8] = PTPPacket.masterA, from start: Double, seconds: Double,
                     firstSequence: Int = 0, host: String = "192.168.1.20", followUp: Bool = true, copies: Int = 1,
                     skip: Set<Int> = [], grandmaster: [UInt8]? = nil, interface: String = "") -> [PTPEvent] {
        var events: [PTPEvent] = []
        let count = Int(seconds * 8)
        for index in 0..<count {
            let now = start + Double(index) / 8
            let sequence = UInt16(truncatingIfNeeded: firstSequence + index)
            if index % 16 == 0, let message = PTP.parse(PTPPacket.announce(clock: clock, sequence: UInt16(index / 16),
                                                                         grandmaster: grandmaster ?? clock)) {
                for _ in 0..<copies { events += monitor.receive(message, layer2: false, interface: interface, from: host, at: now) }
            }
            if !skip.contains(index), let message = PTP.parse(PTPPacket.sync(clock: clock, sequence: sequence)) {
                for _ in 0..<copies { events += monitor.receive(message, layer2: false, interface: interface, from: host, at: now) }
            }
            if followUp, !skip.contains(index),
               let message = PTP.parse(PTPPacket.followUp(clock: clock, sequence: sequence, seconds: 1_797_811_237 + UInt64(index / 8))) {
                for _ in 0..<copies { events += monitor.receive(message, layer2: false, interface: interface, from: host, at: now + 0.001) }
            }
            events += monitor.poll(at: now + 0.002)
        }
        return events
    }

    func testFindsTheMaster() throws {
        var monitor = PTPMonitor()
        let events = run(&monitor, from: 100, seconds: 3)
        XCTAssertEqual(events.map(\.kind), [.clock, .grandmaster, .sync])
        XCTAssertEqual(events[0].text, "New clock at 192.168.1.20")
        XCTAssertEqual(events[2].text, "Sync running, 8 per second, two-step")
        XCTAssertFalse(events.contains(where: \.fault))

        let domains = monitor.snapshot(at: 103)
        XCTAssertEqual(domains.count, 1)
        let domain = try XCTUnwrap(domains.first)
        XCTAssertEqual(domain.key.label, "PTPv2 domain 0")
        XCTAssertEqual(domain.state, .running)
        XCTAssertEqual(domain.masters, 1)
        XCTAssertEqual(domain.master?.clock, "00-1D-C1-FF-FE-0A-0B-0C")
        XCTAssertEqual(domain.master?.host, "192.168.1.20")
        XCTAssertEqual(domain.master?.role, .master)
        XCTAssertEqual(domain.master?.syncRate, 8)
        XCTAssertEqual(domain.master?.announceRate, 0.5)
        XCTAssertEqual(domain.master?.lost, 0)
        XCTAssertEqual(domain.grandmaster?.clockClass, 6)
        XCTAssertEqual(domain.syncLog, -3)
        XCTAssertEqual(domain.announceLog, 1)
        XCTAssertTrue(domain.twoStep)
        XCTAssertFalse(domain.followUpMissing)
        XCTAssertEqual(domain.jitter, 0)
        XCTAssertEqual(domain.time?.seconds, 1_797_811_239)
        XCTAssertTrue(domain.ptpTimescale)
    }

    func testReportsLostSync() throws {
        var monitor = PTPMonitor()
        run(&monitor, from: 100, seconds: 2)
        XCTAssertEqual(monitor.poll(at: 104), [])
        let events = monitor.poll(at: 105)
        XCTAssertEqual(events.map(\.kind), [.lost])
        XCTAssertEqual(events.first?.text, "Sync lost: no packet for 3 seconds")
        XCTAssertEqual(events.first?.fault, true)
        XCTAssertEqual(monitor.poll(at: 106), [])

        // The last values stay readable, the master is no master any more.
        let domain = try XCTUnwrap(monitor.snapshot(at: 115).first)
        XCTAssertEqual(domain.state, .lost)
        XCTAssertEqual(domain.masters, 0)
        XCTAssertEqual(domain.grandmaster?.identity, "00-1D-C1-FF-FE-0A-0B-0C")
        XCTAssertEqual(domain.master?.role, .quiet)
        XCTAssertEqual(domain.master?.active, false)
        XCTAssertNil(domain.jitter)

        // It comes back: one more line, and no packets counted as missing for the pause.
        let again = run(&monitor, from: 120, seconds: 1, firstSequence: 5000)
        XCTAssertEqual(again.map(\.kind), [.sync])
        XCTAssertEqual(monitor.snapshot(at: 121).first?.state, .running)
        XCTAssertEqual(monitor.snapshot(at: 121).first?.master?.lost, 0)
    }

    func testCountsMissingPackets() throws {
        var monitor = PTPMonitor()
        let events = run(&monitor, from: 100, seconds: 3, skip: [9, 10, 17])
        let gaps = events.filter { $0.kind == .gap }
        XCTAssertEqual(gaps.map(\.text), ["2 Sync packets missing", "1 Sync packet missing"])
        XCTAssertTrue(gaps.allSatisfy(\.fault))
        XCTAssertEqual(monitor.snapshot(at: 103).first?.master?.lost, 3)
        XCTAssertEqual(monitor.snapshot(at: 103).first?.state, .running)
    }

    func testSequenceWrapsWithoutAGap() {
        var monitor = PTPMonitor()
        let events = run(&monitor, from: 100, seconds: 2, firstSequence: 65_530)
        XCTAssertFalse(events.contains { $0.kind == .gap })
        XCTAssertEqual(monitor.snapshot(at: 102).first?.master?.lost, 0)
    }

    func testCopiesFromASecondInterfaceAreIgnored() throws {
        var monitor = PTPMonitor()
        let events = run(&monitor, from: 100, seconds: 3, copies: 2)
        XCTAssertEqual(events.map(\.kind), [.clock, .grandmaster, .sync])
        let domain = try XCTUnwrap(monitor.snapshot(at: 103).first)
        XCTAssertEqual(domain.master?.syncRate, 8)
        XCTAssertEqual(domain.master?.announceRate, 0.5)
    }

    func testTwoMastersAreAConflict() throws {
        var monitor = PTPMonitor()
        var events: [PTPEvent] = []
        for second in 0..<6 {
            events += run(&monitor, clock: PTPPacket.masterA, from: 100 + Double(second), seconds: 1, firstSequence: second * 8)
            events += run(&monitor, clock: PTPPacket.masterB, from: 100.03 + Double(second), seconds: 1,
                          firstSequence: second * 8, host: "192.168.1.30")
        }
        let conflicts = events.filter { $0.kind == .conflict }
        XCTAssertEqual(conflicts.count, 1)
        XCTAssertEqual(conflicts.first?.text,
                       "2 masters send Sync on this domain: 00-0B-72-FF-FE-01-02-03 and 00-1D-C1-FF-FE-0A-0B-0C")
        XCTAssertEqual(conflicts.first?.clock, "")
        XCTAssertEqual(conflicts.first?.fault, true)
        var domain = try XCTUnwrap(monitor.snapshot(at: 106).first)
        XCTAssertEqual(domain.state, .conflict)
        XCTAssertEqual(domain.masters, 2)
        // The one that was there first is shown.
        XCTAssertEqual(domain.master?.clock, "00-1D-C1-FF-FE-0A-0B-0C")

        // B gives up: A is the master again.
        events = []
        for second in 6..<11 {
            events += run(&monitor, clock: PTPPacket.masterA, from: 100 + Double(second), seconds: 1, firstSequence: second * 8)
        }
        XCTAssertEqual(events.map(\.kind), [.lost, .conflict])
        XCTAssertEqual(events.last?.text, "One master on this domain again")
        XCTAssertEqual(events.last?.fault, false)
        domain = try XCTUnwrap(monitor.snapshot(at: 111).first)
        XCTAssertEqual(domain.state, .running)
        XCTAssertEqual(domain.masters, 1)
    }

    func testAChangeOfMasterIsNoConflict() throws {
        var monitor = PTPMonitor()
        var events = run(&monitor, clock: PTPPacket.masterA, from: 100, seconds: 5)
        // B takes over while A still sends for a second.
        events += run(&monitor, clock: PTPPacket.masterB, from: 104, seconds: 8, host: "192.168.1.30")
        XCTAssertFalse(events.contains { $0.kind == .conflict })
        XCTAssertEqual(events.filter { $0.kind == .lost }.map(\.clock), ["00-1D-C1-FF-FE-0A-0B-0C"])
        // A announced last at 104; after its announce timeout it is no master any more.
        events += run(&monitor, clock: PTPPacket.masterB, from: 112, seconds: 2, firstSequence: 64, host: "192.168.1.30")
        XCTAssertFalse(events.contains { $0.kind == .conflict })
        let domain = try XCTUnwrap(monitor.snapshot(at: 114).first)
        XCTAssertEqual(domain.state, .running)
        XCTAssertEqual(domain.master?.clock, "00-0B-72-FF-FE-01-02-03")
        XCTAssertEqual(domain.clocks.map(\.role), [.master, .quiet])
    }

    func testMissingFollowUp() throws {
        var monitor = PTPMonitor()
        var events = run(&monitor, from: 100, seconds: 2, followUp: false)
        XCTAssertEqual(events.filter { $0.kind == .followUp }.map(\.text),
                       ["Follow_Up missing: Sync is two-step, the exact time never follows"])
        XCTAssertEqual(monitor.snapshot(at: 102).first?.followUpMissing, true)
        XCTAssertNil(monitor.snapshot(at: 102).first?.time)

        events = run(&monitor, from: 102, seconds: 1, firstSequence: 16)
        XCTAssertEqual(events.filter { $0.kind == .followUp }.map(\.text), ["Follow_Up is back"])
        XCTAssertEqual(monitor.snapshot(at: 103).first?.followUpMissing, false)
    }

    func testSlavesWithoutAMaster() throws {
        var monitor = PTPMonitor()
        for index in 0..<4 {
            let message = try XCTUnwrap(PTP.parse(PTPPacket.delayRequest(sequence: UInt16(index))))
            _ = monitor.receive(message, layer2: false, from: "192.168.1.41", at: 100 + Double(index))
        }
        XCTAssertEqual(monitor.poll(at: 104), [])
        let domain = try XCTUnwrap(monitor.snapshot(at: 104).first)
        XCTAssertEqual(domain.state, .noMaster)
        XCTAssertNil(domain.master)
        XCTAssertEqual(domain.clocks.map(\.role), [.slave])
        XCTAssertEqual(domain.clocks.first?.requestRate, 1)
    }

    func testANewGrandmasterIsReported() throws {
        var monitor = PTPMonitor()
        run(&monitor, from: 100, seconds: 2)
        // The master is a boundary clock that now follows another grandmaster.
        let events = run(&monitor, from: 102, seconds: 2, firstSequence: 16, grandmaster: PTPPacket.masterB)
        XCTAssertEqual(events.map(\.kind), [.grandmaster])
        XCTAssertTrue(try XCTUnwrap(events.first).text.hasPrefix(
            "Grandmaster changed from 00-1D-C1-FF-FE-0A-0B-0C to 00-0B-72-FF-FE-01-02-03: priority 128/127"))
        XCTAssertEqual(monitor.snapshot(at: 104).first?.grandmaster?.identity, "00-0B-72-FF-FE-01-02-03")
    }

    /// One Sync with its Follow_Up.
    private func sync(_ monitor: inout PTPMonitor, clock: [UInt8], sequence: Int, at now: Double, host: String) -> [PTPEvent] {
        var events: [PTPEvent] = []
        let number = UInt16(truncatingIfNeeded: sequence)
        if let message = PTP.parse(PTPPacket.sync(clock: clock, sequence: number)) {
            events += monitor.receive(message, layer2: false, from: host, at: now)
        }
        if let message = PTP.parse(PTPPacket.followUp(clock: clock, sequence: number, seconds: 1_797_811_237)) {
            events += monitor.receive(message, layer2: false, from: host, at: now + 0.001)
        }
        return events
    }

    func testALongHandoverIsNoConflict() throws {
        var monitor = PTPMonitor()
        var events: [PTPEvent] = []
        // B takes over at 104, and A only gives up three and a half seconds later.
        for step in 0..<(14 * 8) {
            let now = 100 + Double(step) / 8
            if now < 107.5 { events += sync(&monitor, clock: PTPPacket.masterA, sequence: step, at: now, host: "192.168.1.20") }
            if now >= 104 { events += sync(&monitor, clock: PTPPacket.masterB, sequence: step, at: now + 0.01, host: "192.168.1.30") }
            events += monitor.poll(at: now + 0.02)
        }
        XCTAssertFalse(events.contains { $0.kind == .conflict })
        XCTAssertEqual(events.filter { $0.kind == .lost }.map(\.clock), ["00-1D-C1-FF-FE-0A-0B-0C"])
        let domain = try XCTUnwrap(monitor.snapshot(at: 114).first)
        XCTAssertEqual(domain.state, .running)
        XCTAssertEqual(domain.master?.clock, "00-0B-72-FF-FE-01-02-03")
    }

    func testUDPIsNeverGPTP() throws {
        // Over UDP the bit that marks gPTP on Ethernet only says that event messages are padded.
        let padded = try XCTUnwrap(PTP.parse(PTPPacket.sync(sequence: 1, transport: 1)))
        XCTAssertTrue(padded.gPTP)
        XCTAssertEqual(PTPMonitor.key(for: padded, layer2: false).label, "PTPv2 domain 0")
        XCTAssertEqual(PTPMonitor.key(for: padded, layer2: true).label, "gPTP domain 0")

        var monitor = PTPMonitor()
        _ = monitor.receive(padded, layer2: false, from: "192.168.1.20", at: 100)
        let announce = try XCTUnwrap(PTP.parse(PTPPacket.announce(sequence: 0)))
        _ = monitor.receive(announce, layer2: false, from: "192.168.1.20", at: 100.01)
        let domains = monitor.snapshot(at: 100.1)
        XCTAssertEqual(domains.map(\.key.label), ["PTPv2 domain 0"])
        XCTAssertEqual(domains.first?.grandmaster?.clockClass, 6)
        XCTAssertEqual(domains.first?.state, .running)
    }

    func testInterfacesAreKeptApart() {
        var monitor = PTPMonitor()
        var events: [PTPEvent] = []
        // Two networks, each with its own master, on two interfaces of this Mac.
        for second in 0..<6 {
            events += run(&monitor, clock: PTPPacket.masterA, from: 100 + Double(second), seconds: 1,
                          firstSequence: second * 8, interface: "en0")
            events += run(&monitor, clock: PTPPacket.masterB, from: 100.03 + Double(second), seconds: 1,
                          firstSequence: second * 8, host: "10.0.0.30", interface: "en7")
        }
        XCTAssertFalse(events.contains { $0.kind == .conflict })
        let domains = monitor.snapshot(at: 106)
        XCTAssertEqual(domains.map(\.key.place), ["PTPv2 domain 0 · en0", "PTPv2 domain 0 · en7"])
        XCTAssertEqual(domains.map(\.state), [.running, .running])
        XCTAssertEqual(domains.map(\.clocks.count), [1, 1])
        XCTAssertEqual(domains.first?.key.label, "PTPv2 domain 0")
    }

    func testSlowRatesKeepTheirValue() throws {
        var monitor = PTPMonitor()
        let first = try XCTUnwrap(PTP.parse(PTPPacket.announce(sequence: 0)))
        _ = monitor.receive(first, layer2: false, from: "192.168.1.20", at: 100)
        // One Announce is enough to know that the clock announces; a rate needs two.
        var clock = try XCTUnwrap(monitor.snapshot(at: 100.5).first?.clocks.first)
        XCTAssertTrue(clock.announcing)
        XCTAssertEqual(clock.announceRate, 0)
        for index in 1..<5 {
            let message = try XCTUnwrap(PTP.parse(PTPPacket.announce(sequence: UInt16(index))))
            _ = monitor.receive(message, layer2: false, from: "192.168.1.20", at: 100 + Double(index) * 4)
        }
        // A slave that asks every eight seconds.
        for index in 0..<3 {
            let message = try XCTUnwrap(PTP.parse(PTPPacket.delayRequest(sequence: UInt16(index))))
            _ = monitor.receive(message, layer2: false, from: "192.168.1.40", at: 100 + Double(index) * 8)
        }
        let clocks = try XCTUnwrap(monitor.snapshot(at: 117).first?.clocks)
        clock = try XCTUnwrap(clocks.first { $0.role == .master })
        XCTAssertEqual(clock.announceRate, 0.25)
        XCTAssertTrue(clock.announcing)
        XCTAssertEqual(clocks.first { $0.role == .slave }?.requestRate, 0.125)
    }

    func testAMasterGetsInWhenTheListIsFull() throws {
        var monitor = PTPMonitor()
        func slave(_ index: Int) -> [UInt8] { [0x00, 0x60, 0x74, 0xFF, 0xFE, UInt8(index >> 8), UInt8(index & 0xFF), 0x01] }
        for index in 0..<(PTPMonitor.maxClocks + 5) {
            let message = try XCTUnwrap(PTP.parse(PTPPacket.delayRequest(clock: slave(index), sequence: 1)))
            _ = monitor.receive(message, layer2: false, from: "192.168.1.40", at: 100 + Double(index) / 1000)
        }
        var domain = try XCTUnwrap(monitor.snapshot(at: 101).first)
        XCTAssertEqual(domain.clocks.count, PTPMonitor.maxClocks)
        XCTAssertEqual(domain.state, .noMaster)

        let events = run(&monitor, from: 101, seconds: 2)
        XCTAssertEqual(events.map(\.kind), [.clock, .grandmaster, .sync])
        domain = try XCTUnwrap(monitor.snapshot(at: 103).first)
        XCTAssertEqual(domain.state, .running)
        XCTAssertEqual(domain.master?.clock, "00-1D-C1-FF-FE-0A-0B-0C")
        XCTAssertEqual(domain.clocks.count, PTPMonitor.maxClocks)
        // The clock that had been silent the longest made room.
        XCTAssertFalse(domain.clocks.contains { $0.clock == PTP.identity(slave(0)) })
        XCTAssertTrue(domain.clocks.contains { $0.clock == PTP.identity(slave(1)) })
    }

    func testVersionsAndDomainsDoNotMix() throws {
        var monitor = PTPMonitor()
        run(&monitor, from: 100, seconds: 1)
        for index in 0..<4 {
            let now = 100 + Double(index) / 4
            let dante = try XCTUnwrap(PTP.parse(PTPPacket.syncVersion1(sequence: UInt16(index))))
            _ = monitor.receive(dante, layer2: false, from: "169.254.20.7", at: now)
            let milan = try XCTUnwrap(PTP.parse(PTPPacket.sync(sequence: UInt16(index), transport: 1)))
            _ = monitor.receive(milan, layer2: true, from: "00:1D:C1:0A:0B:0C (en5)", at: now)
            let video = try XCTUnwrap(PTP.parse(PTPPacket.sync(domain: 127, sequence: UInt16(index))))
            _ = monitor.receive(video, layer2: false, from: "192.168.1.20", at: now)
        }
        let domains = monitor.snapshot(at: 101)
        XCTAssertEqual(domains.map(\.key.label), ["PTPv1 _DFLT", "PTPv2 domain 0", "PTPv2 domain 127", "gPTP domain 0"])
        XCTAssertTrue(domains.allSatisfy { $0.state == .running && $0.masters == 1 })
        // Version 1 names its grandmaster in the Sync itself.
        XCTAssertEqual(domains[0].grandmaster?.identity, "00-1D-C1-AA-BB-CC")
        XCTAssertEqual(domains[0].master?.syncRate, 4)
        XCTAssertEqual(domains[0].syncLog, -2)
    }
}

final class PTPCaptureTests: XCTestCase {
    private let ports: [UInt16] = [319, 320]

    func testMessagesOverUDP() throws {
        let message = PTPPacket.sync(sequence: 9)
        var found = try XCTUnwrap(PTP.captured(fromEthernetFrame: PTPPacket.udpFrame(message, port: 319), ports: ports))
        XCTAssertEqual(found.message, message)
        XCTAssertEqual(found.source, "192.168.1.20")
        XCTAssertFalse(found.layer2)
        XCTAssertNil(found.vlan)

        // Behind a VLAN tag, with options in the IP header, and with the padding of a short frame.
        let announce = PTPPacket.announce(sequence: 3)
        found = try XCTUnwrap(PTP.captured(fromEthernetFrame: PTPPacket.udpFrame(announce, port: 320, tagged: true, options: 8,
                                                                               padding: 6), ports: ports))
        XCTAssertEqual(found.message, announce)
        XCTAssertEqual(found.vlan, 2)
        XCTAssertEqual(PTP.parse(found.message)?.grandmaster?.clockClass, 6)

        XCTAssertNil(PTP.captured(fromEthernetFrame: PTPPacket.udpFrame(message, port: 5353), ports: ports))
        XCTAssertNil(PTP.captured(fromEthernetFrame: PTPPacket.udpFrame(message, port: 319, proto: 6), ports: ports))
        // Pieces of a split packet: the first one, and a later one.
        XCTAssertNil(PTP.captured(fromEthernetFrame: PTPPacket.udpFrame(message, port: 319, fragment: 0x2000), ports: ports))
        XCTAssertNil(PTP.captured(fromEthernetFrame: PTPPacket.udpFrame(message, port: 319, fragment: 0x0010), ports: ports))
        XCTAssertNil(PTP.captured(fromEthernetFrame: PTPPacket.udpFrame(message, port: 319).prefix(60), ports: ports))
        XCTAssertNil(PTP.captured(fromEthernetFrame: Data([1, 2, 3]), ports: ports))
    }

    func testMessagesStraightOnEthernet() throws {
        let message = PTPPacket.sync(sequence: 5, transport: 1)
        let addresses: [UInt8] = [0x01, 0x80, 0xC2, 0x00, 0x00, 0x0E, 0x00, 0x1D, 0xC1, 0x0A, 0x0B, 0x0C]
        let found = try XCTUnwrap(PTP.captured(fromEthernetFrame: Data(addresses + [0x88, 0xF7] + message), ports: ports))
        XCTAssertEqual(found.message, message)
        XCTAssertEqual(found.source, "00:1D:C1:0A:0B:0C")
        XCTAssertTrue(found.layer2)
        XCTAssertNil(found.vlan)
        let tagged = Data(addresses + [0x81, 0x00, 0x00, 0x02, 0x88, 0xF7] + message)
        XCTAssertEqual(PTP.captured(fromEthernetFrame: tagged, ports: ports)?.message, message)
        // The number of the VLAN is the lower twelve bits; a tag with number 0 only carries a priority.
        let numbered = Data(addresses + [0x81, 0x00, 0xA0, 0x14, 0x88, 0xF7] + message)
        XCTAssertEqual(PTP.captured(fromEthernetFrame: numbered, ports: ports)?.vlan, 20)
        let priority = try XCTUnwrap(PTP.captured(fromEthernetFrame: Data(addresses + [0x81, 0x00, 0xA0, 0x00, 0x88, 0xF7] + message),
                                                  ports: ports))
        XCTAssertNil(priority.vlan)
        XCTAssertEqual(priority.message, message)
        XCTAssertNil(PTP.captured(fromEthernetFrame: Data(addresses + [0x86, 0xDD] + message), ports: ports))
    }

    /// Runs a filter program the way the capture device of the system does.
    private func passes(_ program: [PTP.FilterInstruction], _ data: Data) -> Bool {
        let frame = [UInt8](data)
        var a: UInt32 = 0, x = 0, counter = 0
        while counter < program.count {
            let step = program[counter]
            counter += 1
            let at = Int(step.value)
            switch step.code {
            case 0x28:
                guard at + 2 <= frame.count else { return false }
                a = UInt32(frame[at]) << 8 | UInt32(frame[at + 1])
            case 0x30:
                guard at < frame.count else { return false }
                a = UInt32(frame[at])
            case 0xB1:
                guard at < frame.count else { return false }
                x = Int(frame[at] & 0x0F) * 4
            case 0x48:
                guard x + at + 2 <= frame.count else { return false }
                a = UInt32(frame[x + at]) << 8 | UInt32(frame[x + at + 1])
            case 0x15:
                counter += Int(a == step.value ? step.jumpTrue : step.jumpFalse)
            case 0x45:
                counter += Int(a & step.value != 0 ? step.jumpTrue : step.jumpFalse)
            case 0x06:
                return step.value != 0
            default:
                XCTFail("Unknown instruction \(step.code)")
                return false
            }
        }
        XCTFail("The program ran off its end")
        return false
    }

    func testTheFilterLetsThroughWhatIsRead() {
        let message = PTPPacket.sync(sequence: 9)
        let addresses: [UInt8] = [0x01, 0x80, 0xC2, 0x00, 0x00, 0x0E, 0x00, 0x1D, 0xC1, 0x0A, 0x0B, 0x0C]
        let frames: [(Data, Bool)] = [
            (PTPPacket.udpFrame(message, port: 319), true),
            (PTPPacket.udpFrame(message, port: 320), true),
            (PTPPacket.udpFrame(message, port: 320, options: 12), true),
            (PTPPacket.udpFrame(message, port: 319, tagged: true), true),
            (PTPPacket.udpFrame(message, port: 320, tagged: true, options: 4), true),
            (PTPPacket.udpFrame(message, port: 319, fragment: 0), true),
            (PTPPacket.udpFrame(message, port: 321), false),
            (PTPPacket.udpFrame(message, port: 5353, tagged: true), false),
            (PTPPacket.udpFrame(message, port: 319, proto: 6), false),
            (PTPPacket.udpFrame(message, port: 319, fragment: 0x2000), false),
            (PTPPacket.udpFrame(message, port: 319, fragment: 0x0010), false),
            (PTPPacket.udpFrame(message, port: 319, tagged: true, fragment: 0x2000), false),
            (Data(addresses + [0x88, 0xF7] + message), true),
            (Data(addresses + [0x81, 0x00, 0x00, 0x02, 0x88, 0xF7] + message), true),
            (Data(addresses + [0x86, 0xDD] + message), false),
            (Data(addresses + [0x81, 0x00, 0x00, 0x02, 0x86, 0xDD] + message), false),
            (Data(addresses + [0x08]), false),
        ]
        let program = PTP.captureFilter(ports: ports)
        for (index, (frame, expected)) in frames.enumerated() {
            XCTAssertEqual(passes(program, frame), expected, "frame \(index)")
            XCTAssertEqual(PTP.captured(fromEthernetFrame: frame, ports: ports) != nil, expected, "frame \(index)")
        }
        // Without ports only PTP straight on Ethernet is let through.
        let ethernetOnly = PTP.captureFilter(ports: [])
        XCTAssertEqual(frames.map { passes(ethernetOnly, $0.0) },
                       frames.indices.map { $0 == 12 || $0 == 13 })
        // Every jump stays inside the program.
        for (index, step) in program.enumerated() where step.code == 0x15 || step.code == 0x45 {
            XCTAssertLessThan(index + 1 + Int(max(step.jumpTrue, step.jumpFalse)), program.count)
        }
    }
}
