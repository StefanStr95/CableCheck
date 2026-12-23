import Accelerate
import CableCheckCore
import CoreAudio
import Foundation

enum ChannelSource: UInt8 {
    case off = 0
    case generator = 1
    case ltc = 2
}

struct AudioRenderParams {
    var routing: [UInt8] = []
    var waveform: Waveform = .sine
    var frequency: Double = 1000
    var generatorGain: Float = 0.1
    var ltcGain: Float = 0.25
    var ltcInputChannel = -1
    /// Input channels that are being listened to.
    var monitorInputs: [Int] = []
    /// First output channel that plays the monitor signal, and how many carry it.
    var monitorOutFirst = 0
    var monitorOutCount = 0
    var monitorGain: Float = 0.1
}

/// Everything that runs on the audio threads: input metering, LTC decoding, input
/// monitoring, the test-signal generator and the LTC encoder. One instance per engine start.
final class AudioRenderCore {
    let inChannels: Int
    let outChannels: Int
    let inRate: Double
    let outRate: Double

    /// Asked for the next LTC word, with the host time at which it will start playing.
    var ltcProvider: ((UInt64) -> (frame: LTCFrame, rate: FrameRate)?)?
    let ltcQueue = RTQueue<LTCDecodedFrame>(capacity: 512)

    // Parameters, handed over from the main thread.
    private let paramLock = UnfairLock()
    private var pending = AudioRenderParams()
    private var pendingVersion: UInt64 = 1

    // Meter values shared with the main thread.
    private let meterLock = UnfairLock()
    private let sharedPeak: UnsafeMutablePointer<Float>
    private let sharedSquares: UnsafeMutablePointer<Float>
    private var sharedFrames = 0

    // Input thread only.
    private let localPeak: UnsafeMutablePointer<Float>
    private let localSquares: UnsafeMutablePointer<Float>
    private var localFrames = 0
    private var decoder: LTCDecoder
    private var inVersion: UInt64 = 0
    private var ltcInputChannel = -1
    private let monitorFlags: UnsafeMutablePointer<Bool>
    private var monitorCount = 0
    private let monitorMix: UnsafeMutablePointer<Float>
    private let monitorBus: MonitorBus

    // Output thread only.
    private var outParams = AudioRenderParams()
    private var outVersion: UInt64 = 0
    private var generator = SignalGenerator()
    private var encoder: LTCEncoder
    private let scratchCapacity = 16_384
    private let generatorBuffer: UnsafeMutablePointer<Float>
    private let ltcBuffer: UnsafeMutablePointer<Float>
    private let channelGain: UnsafeMutablePointer<Float>
    private let channelSource: UnsafeMutablePointer<UInt8>
    private var generatorGain: Float = 0
    private var ltcWasActive = false
    private let monitorBuffer: UnsafeMutablePointer<Float>
    private var monitorGain: Float = 0

    /// `sharedDevice`: input and output run in the same callback, so monitoring needs no cushion.
    init(inChannels: Int, outChannels: Int, inRate: Double, outRate: Double, sharedDevice: Bool) {
        self.inChannels = inChannels
        self.outChannels = outChannels
        self.inRate = inRate
        self.outRate = outRate
        decoder = LTCDecoder(sampleRate: inRate > 0 ? inRate : 48_000)
        encoder = LTCEncoder(sampleRate: outRate > 0 ? outRate : 48_000)

        func buffer<T>(_ count: Int, _ zero: T) -> UnsafeMutablePointer<T> {
            let pointer = UnsafeMutablePointer<T>.allocate(capacity: max(1, count))
            pointer.initialize(repeating: zero, count: max(1, count))
            return pointer
        }
        sharedPeak = buffer(inChannels, Float(0))
        sharedSquares = buffer(inChannels, Float(0))
        localPeak = buffer(inChannels, Float(0))
        localSquares = buffer(inChannels, Float(0))
        generatorBuffer = buffer(scratchCapacity, Float(0))
        ltcBuffer = buffer(scratchCapacity, Float(0))
        channelGain = buffer(outChannels, Float(0))
        channelSource = buffer(outChannels, UInt8(0))
        monitorFlags = buffer(inChannels, false)
        monitorMix = buffer(scratchCapacity, Float(0))
        monitorBuffer = buffer(scratchCapacity, Float(0))
        // Separate devices call back at unrelated moments: keep about 40 ms in reserve.
        monitorBus = MonitorBus(inRate: inRate, outRate: outRate,
                                cushion: sharedDevice ? 0 : max(1024, Int((inRate > 0 ? inRate : 48_000) * 0.04)))
    }

    deinit {
        sharedPeak.deallocate()
        sharedSquares.deallocate()
        localPeak.deallocate()
        localSquares.deallocate()
        generatorBuffer.deallocate()
        ltcBuffer.deallocate()
        channelGain.deallocate()
        channelSource.deallocate()
        monitorFlags.deallocate()
        monitorMix.deallocate()
        monitorBuffer.deallocate()
    }

    // MARK: Main thread

    func setParams(_ params: AudioRenderParams) {
        paramLock.withLock {
            pending = params
            pendingVersion += 1
        }
    }

    /// Copies peak and RMS (linear) since the last call. Returns false when no audio arrived.
    func readMeters(peak: inout [Float], rms: inout [Float]) -> Bool {
        meterLock.lock()
        defer { meterLock.unlock() }
        let frames = sharedFrames
        guard frames > 0 else { return false }
        for channel in 0..<min(inChannels, peak.count, rms.count) {
            peak[channel] = sharedPeak[channel]
            rms[channel] = (sharedSquares[channel] / Float(frames)).squareRoot()
            sharedPeak[channel] = 0
            sharedSquares[channel] = 0
        }
        sharedFrames = 0
        return true
    }

    // MARK: Input thread

    func processInput(_ data: UnsafePointer<AudioBufferList>) {
        if paramLock.tryLock() {
            if pendingVersion != inVersion {
                inVersion = pendingVersion
                if pending.ltcInputChannel != ltcInputChannel {
                    ltcInputChannel = pending.ltcInputChannel
                    decoder.reset()
                }
                let wasMonitoring = monitorCount > 0
                monitorCount = 0
                for index in 0..<inChannels { monitorFlags[index] = false }
                for index in pending.monitorInputs where index >= 0 && index < inChannels {
                    monitorFlags[index] = true
                    monitorCount += 1
                }
                if monitorCount > 0 && !wasMonitoring { monitorBus.reset() }
            }
            paramLock.unlock()
        }
        var monitorFrames = 0

        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: data))
        var channel = 0
        var frames = 0
        for buffer in buffers {
            let count = Int(buffer.mNumberChannels)
            guard count > 0, let raw = buffer.mData else { continue }
            let samples = raw.assumingMemoryBound(to: Float.self)
            frames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * count)
            guard frames > 0 else { continue }
            for offset in 0..<count where channel + offset < inChannels {
                var peak: Float = 0
                var squares: Float = 0
                vDSP_maxmgv(samples + offset, count, &peak, vDSP_Length(frames))
                vDSP_svesq(samples + offset, count, &squares, vDSP_Length(frames))
                let index = channel + offset
                if peak > localPeak[index] { localPeak[index] = peak }
                localSquares[index] += squares
                if index == ltcInputChannel {
                    decoder.process(samples + offset, count: frames, stride: count) { ltcQueue.push($0) }
                }
                if monitorCount > 0, monitorFlags[index], frames <= scratchCapacity {
                    // The first monitored channel starts the mix, the others are added to it.
                    if monitorFrames == 0 {
                        var unity: Float = 1
                        vDSP_vsmul(samples + offset, count, &unity, monitorMix, 1, vDSP_Length(frames))
                        monitorFrames = frames
                    } else {
                        let length = vDSP_Length(min(frames, monitorFrames))
                        vDSP_vadd(samples + offset, count, monitorMix, 1, monitorMix, 1, length)
                    }
                }
            }
            channel += count
        }
        localFrames += frames
        if monitorFrames > 0 { monitorBus.write(monitorMix, count: monitorFrames) }

        if meterLock.tryLock() {
            for index in 0..<inChannels {
                if localPeak[index] > sharedPeak[index] { sharedPeak[index] = localPeak[index] }
                sharedSquares[index] += localSquares[index]
                localPeak[index] = 0
                localSquares[index] = 0
            }
            sharedFrames += localFrames
            localFrames = 0
            meterLock.unlock()
        }
    }

    // MARK: Output thread

    func renderOutput(_ data: UnsafeMutablePointer<AudioBufferList>, hostTime: UInt64) {
        if paramLock.tryLock() {
            if pendingVersion != outVersion {
                outVersion = pendingVersion
                outParams = pending
            }
            paramLock.unlock()
        }

        let buffers = UnsafeMutableAudioBufferListPointer(data)
        var frames = 0
        for buffer in buffers where buffer.mNumberChannels > 0 {
            frames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * Int(buffer.mNumberChannels))
            break
        }
        guard frames > 0, frames <= scratchCapacity else {
            AudioRenderCore.silence(data)
            return
        }

        let routing = outParams.routing
        var needGenerator = false
        var needLTC = false
        for index in 0..<outChannels {
            let target = index < routing.count ? routing[index] : 0
            let playing = channelGain[index] > 0 ? channelSource[index] : 0
            if target == ChannelSource.generator.rawValue || playing == ChannelSource.generator.rawValue { needGenerator = true }
            if target == ChannelSource.ltc.rawValue || playing == ChannelSource.ltc.rawValue { needLTC = true }
        }

        if needGenerator {
            generator.render(into: generatorBuffer, count: frames, waveform: outParams.waveform,
                             frequency: outParams.frequency, sampleRate: outRate)
            var start = generatorGain
            var step = (outParams.generatorGain - generatorGain) / Float(frames)
            vDSP_vrampmul(generatorBuffer, 1, &start, &step, generatorBuffer, 1, vDSP_Length(frames))
            generatorGain = outParams.generatorGain
            var low: Float = -1
            var high: Float = 1
            vDSP_vclip(generatorBuffer, 1, &low, &high, generatorBuffer, 1, vDSP_Length(frames))
        } else {
            generatorGain = 0
        }

        if needLTC {
            let base = hostTime != 0 ? hostTime : HostTime.now()
            let rate = outRate
            encoder.render(into: ltcBuffer, count: frames) { offset in
                ltcProvider?(base + HostTime.ticks(seconds: Double(offset) / rate))
            }
            var gain = outParams.ltcGain
            vDSP_vsmul(ltcBuffer, 1, &gain, ltcBuffer, 1, vDSP_Length(frames))
            ltcWasActive = true
        } else if ltcWasActive {
            encoder.reset()
            ltcWasActive = false
        }

        // Monitor signal, faded in and out over one block.
        let monitorTarget: Float = outParams.monitorInputs.isEmpty || outParams.monitorOutCount <= 0 ? 0 : outParams.monitorGain
        var monitorPlaying = false
        if monitorTarget > 0 || monitorGain > 0 {
            if monitorBus.read(into: monitorBuffer, count: frames) {
                var start = monitorGain
                var step = (monitorTarget - monitorGain) / Float(frames)
                vDSP_vrampmul(monitorBuffer, 1, &start, &step, monitorBuffer, 1, vDSP_Length(frames))
                monitorGain = monitorTarget
                monitorPlaying = true
            } else if monitorTarget == 0 {
                monitorGain = 0
            }
        }
        let monitorFirst = outParams.monitorOutFirst
        let monitorEnd = monitorFirst + outParams.monitorOutCount
        var clipLow: Float = -1
        var clipHigh: Float = 1

        var channel = 0
        for buffer in buffers {
            let count = Int(buffer.mNumberChannels)
            guard count > 0, let raw = buffer.mData else { continue }
            let samples = raw.assumingMemoryBound(to: Float.self)
            let length = vDSP_Length(min(frames, Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * count)))
            for offset in 0..<count {
                let index = channel + offset
                let destination = samples + offset
                guard index < outChannels else {
                    vDSP_vclr(destination, count, length)
                    continue
                }
                let target = index < routing.count ? routing[index] : 0
                var source = channelSource[index]
                var gain = channelGain[index]
                var endGain: Float
                // Fade the old source out over one block before switching to the new one.
                if source != target {
                    if gain > 0 {
                        endGain = 0
                    } else {
                        source = target
                        channelSource[index] = target
                        endGain = target == 0 ? 0 : 1
                    }
                } else {
                    endGain = source == 0 ? 0 : 1
                }
                let input: UnsafeMutablePointer<Float>? = source == ChannelSource.generator.rawValue ? generatorBuffer
                    : source == ChannelSource.ltc.rawValue ? ltcBuffer : nil
                if let input, gain > 0 || endGain > 0 {
                    if gain == endGain {
                        vDSP_vsmul(input, 1, &gain, destination, count, length)
                    } else {
                        var step = (endGain - gain) / Float(frames)
                        vDSP_vrampmul(input, 1, &gain, &step, destination, count, length)
                    }
                } else {
                    vDSP_vclr(destination, count, length)
                    endGain = 0
                }
                channelGain[index] = endGain
                if monitorPlaying, index >= monitorFirst, index < monitorEnd {
                    vDSP_vadd(monitorBuffer, 1, destination, count, destination, count, length)
                    vDSP_vclip(destination, count, &clipLow, &clipHigh, destination, count, length)
                }
            }
            channel += count
        }
    }

    static func silence(_ data: UnsafeMutablePointer<AudioBufferList>) {
        for buffer in UnsafeMutableAudioBufferListPointer(data) {
            if let raw = buffer.mData { memset(raw, 0, Int(buffer.mDataByteSize)) }
        }
    }
}

/// One HAL device with one IOProc.
final class AudioDeviceIO {
    let deviceID: AudioDeviceID
    private var procID: AudioDeviceIOProcID?

    init(deviceID: AudioDeviceID, input: Bool, output: Bool, core: AudioRenderCore) throws {
        self.deviceID = deviceID
        var status = AudioDeviceCreateIOProcIDWithBlock(&procID, deviceID, nil) { _, inputData, _, outputData, outputTime in
            if input { core.processInput(inputData) }
            if output {
                core.renderOutput(outputData, hostTime: outputTime.pointee.mHostTime)
            } else {
                AudioRenderCore.silence(outputData)
            }
        }
        guard status == noErr, procID != nil else { throw AudioError.hal("create IOProc", status) }
        status = AudioDeviceStart(deviceID, procID)
        guard status == noErr else {
            if let procID { AudioDeviceDestroyIOProcID(deviceID, procID) }
            procID = nil
            throw AudioError.hal("start device", status)
        }
    }

    func stop() {
        guard let procID else { return }
        AudioDeviceStop(deviceID, procID)
        AudioDeviceDestroyIOProcID(deviceID, procID)
        self.procID = nil
    }

    deinit { stop() }
}

enum AudioError: LocalizedError {
    case hal(String, OSStatus)

    var errorDescription: String? {
        switch self {
        case .hal(let action, let status): return "Could not \(action) (error \(status))"
        }
    }
}
