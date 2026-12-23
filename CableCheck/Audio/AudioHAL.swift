import CoreAudio
import Foundation

struct AudioDeviceInfo: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let inputChannels: Int
    let outputChannels: Int
    let sampleRate: Double
}

/// Thin helpers around the Core Audio HAL property API.
enum HAL {
    static func address(_ selector: AudioObjectPropertySelector,
                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func value<T>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, default fallback: T) -> T {
        var address = address
        var result = fallback
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &result) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
        }
        return status == noErr ? result : fallback
    }

    static func string(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> String? {
        var address = address
        guard AudioObjectHasProperty(object, &address) else { return nil }
        var result: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &result)
        guard status == noErr, let result else { return nil }
        return result.takeRetainedValue() as String
    }

    static func deviceIDs() -> [AudioDeviceID] {
        var address = HAL.address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    static func channelCount(_ device: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var address = HAL.address(kAudioDevicePropertyStreamConfiguration, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func info(_ device: AudioDeviceID) -> AudioDeviceInfo? {
        guard let uid = string(device, address(kAudioDevicePropertyDeviceUID)) else { return nil }
        let name = string(device, address(kAudioObjectPropertyName)) ?? "Device \(device)"
        let inputs = channelCount(device, scope: kAudioObjectPropertyScopeInput)
        let outputs = channelCount(device, scope: kAudioObjectPropertyScopeOutput)
        guard inputs > 0 || outputs > 0 else { return nil }
        let rate = value(device, address(kAudioDevicePropertyNominalSampleRate), default: Float64(0))
        return AudioDeviceInfo(id: device, uid: uid, name: name, inputChannels: inputs, outputChannels: outputs, sampleRate: rate)
    }

    static func allDevices() -> [AudioDeviceInfo] {
        deviceIDs().compactMap(info).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func defaultDevice(input: Bool) -> AudioDeviceID? {
        let selector = input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice
        let id = value(AudioObjectID(kAudioObjectSystemObject), address(selector), default: AudioDeviceID(0))
        return id == 0 ? nil : id
    }

    /// Channel names as the driver reports them, falling back to the channel number.
    static func channelNames(_ device: AudioDeviceID, scope: AudioObjectPropertyScope, count: Int) -> [String] {
        (0..<count).map { index in
            let name = string(device, address(kAudioObjectPropertyElementName, scope: scope, element: UInt32(index + 1)))
            if let name, !name.isEmpty { return name }
            return "\(index + 1)"
        }
    }
}

/// Keeps a HAL property listener registered for as long as the object lives. Callbacks arrive on the main queue.
final class HALListener {
    private let object: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let block: AudioObjectPropertyListenerBlock

    init(object: AudioObjectID, selector: AudioObjectPropertySelector, handler: @escaping () -> Void) {
        self.object = object
        address = HAL.address(selector)
        block = { _, _ in handler() }
        AudioObjectAddPropertyListenerBlock(object, &address, DispatchQueue.main, block)
    }

    deinit {
        AudioObjectRemovePropertyListenerBlock(object, &address, DispatchQueue.main, block)
    }
}
