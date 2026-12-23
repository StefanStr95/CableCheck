import CableCheckCore
import CoreMIDI
import SwiftUI

struct MIDIPort: Identifiable, Hashable {
    let id: MIDIUniqueID
    let name: String
    let endpoint: MIDIEndpointRef
    /// A virtual port created by this app.
    let isVirtual: Bool
}

/// Receive side. Called on CoreMIDI's thread; everything it touches is locked.
final class MIDIRouter {
    private let lock = UnfairLock()
    private var names: [MIDIUniqueID: String] = [:]
    private var parsers: [MIDIUniqueID: UMPParser] = [:]
    private var last: [MIDIUniqueID: (text: String, host: UInt64)] = [:]
    private var logRealtime = false
    private var tempo: [MIDIUniqueID: TempoMeter] = [:]
    private let log: LogStore
    private let activity: ActivityStore
    private let mtc: MTCReceiver

    init(log: LogStore, activity: ActivityStore, mtc: MTCReceiver) {
        self.log = log
        self.activity = activity
        self.mtc = mtc
    }

    func setNames(_ names: [MIDIUniqueID: String]) {
        lock.withLock { self.names = names }
    }

    func setLogRealtime(_ enabled: Bool) {
        lock.withLock { logRealtime = enabled }
    }

    /// Last message text per input, the inputs that received something just now,
    /// and the tempo of every input that is receiving MIDI clock.
    func snapshot() -> (texts: [MIDIUniqueID: String], active: Set<MIDIUniqueID>, tempo: [MIDIUniqueID: Double]) {
        let now = HostTime.now()
        let seconds = HostTime.seconds(now)
        return lock.withLock {
            var running: [MIDIUniqueID: Double] = [:]
            for (uid, meter) in tempo where meter.isRunning(at: seconds) {
                if let bpm = meter.bpm { running[uid] = bpm }
            }
            return (last.mapValues(\.text),
                    Set(last.filter { HostTime.elapsed(from: $0.value.host, to: now) < 0.15 }.keys),
                    running)
        }
    }

    func receive(_ list: UnsafePointer<MIDIEventList>, uid: MIDIUniqueID) {
        let now = HostTime.now()
        var messages: [(bytes: [UInt8], host: UInt64)] = []
        let (name, realtime): (String, Bool) = lock.withLock {
            var parser = parsers[uid] ?? UMPParser()
            let packetOffset = MemoryLayout<MIDIEventList>.offset(of: \MIDIEventList.packet) ?? 8
            let wordsOffset = MemoryLayout<MIDIEventPacket>.offset(of: \MIDIEventPacket.words) ?? 12
            var packet = UnsafeRawPointer(list).advanced(by: packetOffset).assumingMemoryBound(to: MIDIEventPacket.self)
            for _ in 0..<list.pointee.numPackets {
                let stamp = packet.pointee.timeStamp
                let words = UnsafeRawPointer(packet).advanced(by: wordsOffset).assumingMemoryBound(to: UInt32.self)
                let buffer = UnsafeBufferPointer(start: words, count: Int(packet.pointee.wordCount))
                parser.parse(buffer) { messages.append(($0, stamp == 0 ? now : stamp)) }
                packet = UnsafePointer(MIDIEventPacketNext(packet))
            }
            parsers[uid] = parser
            return (names[uid] ?? "Unknown", logRealtime)
        }
        guard !messages.isEmpty else { return }

        let clocks = messages.filter { $0.bytes[0] == 0xF8 }.map { HostTime.seconds($0.host) }
        if !clocks.isEmpty {
            lock.withLock {
                var meter = tempo[uid] ?? TempoMeter()
                for time in clocks { meter.clock(at: time) }
                tempo[uid] = meter
            }
        }

        var lastText: String?
        for message in messages {
            let bytes = message.bytes
            switch bytes[0] {
            case 0xF1:
                mtc.quarterFrame(bytes.count > 1 ? bytes[1] : 0, host: message.host, source: uid, name: name)
                if !realtime { continue }
            case 0xF8, 0xFE:
                if !realtime { continue }
            case 0xF0:
                if let full = MTC.parseFullFrame(bytes) {
                    mtc.fullFrame(full.timecode, rateCode: full.rateCode, host: message.host, source: uid, name: name)
                }
            default:
                break
            }
            let text = MIDIText.describe(bytes)
            log.log(.midi, .input, source: name, text)
            lastText = text
        }
        activity.mark(.midi, output: false)
        lock.withLock { last[uid] = (lastText ?? last[uid]?.text ?? "", now) }
    }
}

/// Sends MIDI clock, 24 per quarter note, on its own high-priority thread.
final class MIDIClockSender {
    private let activity: ActivityStore
    private let lock = UnfairLock()
    private var running = false
    private var bpm = 120.0
    private var send: (([UInt8]) -> Void)?

    init(activity: ActivityStore) {
        self.activity = activity
        let thread = Thread { [weak self] in self?.run() }
        thread.name = "CableCheck MIDI clock"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func configure(running: Bool, bpm: Double, send: (([UInt8]) -> Void)?) {
        lock.withLock {
            self.running = running
            self.bpm = bpm
            self.send = send
        }
    }

    private func run() {
        ThreadPriority.makeCurrentThreadTimeCritical()
        var next: UInt64 = 0
        var wasRunning = false
        var count = 0
        while true {
            guard lock.withLock({ self.running && self.send != nil }) else {
                wasRunning = false
                usleep(10_000)
                continue
            }
            let now = HostTime.now()
            // Start now, and start over after the Mac slept or the thread was held up.
            if !wasRunning || HostTime.elapsed(from: next, to: now) > 0.5 {
                next = now
                wasRunning = true
            }
            mach_wait_until(next)
            // Read after the wait, so nothing goes out once the clock was switched off.
            let (running, bpm, send): (Bool, Double, (([UInt8]) -> Void)?) = lock.withLock { (self.running, self.bpm, self.send) }
            guard running, let send else { continue }
            send([0xF8])
            if count % 24 == 0 { activity.mark(.midi, output: true) }
            count += 1
            next += HostTime.ticks(seconds: 60 / max(1, bpm) / 24)
        }
    }
}

@MainActor
final class MIDIEngine: ObservableObject {
    @Published private(set) var inputs: [MIDIPort] = []
    @Published private(set) var outputs: [MIDIPort] = []
    @Published private(set) var virtualNames: [String]
    @Published private(set) var disabledInputs: Set<String>
    @Published private(set) var lastMessages: [MIDIUniqueID: String] = [:]
    @Published private(set) var activeInputs: Set<MIDIUniqueID> = []
    @Published private(set) var errorText: String?

    @Published var outPort: MIDIUniqueID {
        didSet {
            if !substituting { Defaults.set(Int(outPort), "midi.outPort") }
            refreshClock()
        }
    }
    /// True while `outPort` is replaced by another port because the chosen one is missing.
    private var substituting = false
    @Published var channel = 1
    @Published var note = 60
    @Published var velocity = 100
    @Published var ccNumber = 7
    @Published var ccValue = 0
    @Published var program = 0
    @Published var logRealtime = false { didSet { router.setLogRealtime(logRealtime) } }

    /// Tempo of every input that is receiving MIDI clock.
    @Published private(set) var tempo: [MIDIUniqueID: Double] = [:]
    @Published var clockBPM: Double { didSet { clockBPMChanged() } }
    /// Off after every start.
    @Published private(set) var clockRunning = false

    /// 0...126 is one device, 127 addresses all of them.
    @Published var showDevice: Int { didSet { Defaults.set(showDevice, "midi.showDevice") } }
    @Published var mscFormat: UInt8 { didSet { Defaults.set(Int(mscFormat), "midi.mscFormat") } }
    @Published var mscCue: String { didSet { Defaults.set(mscCue, "midi.mscCue") } }
    @Published var mscList: String { didSet { Defaults.set(mscList, "midi.mscList") } }

    /// Called after the list of ports changed.
    var onPortsChanged: (() -> Void)?

    private let log: LogStore
    private let activity: ActivityStore
    private let router: MIDIRouter
    private var client = MIDIClientRef()
    private var inPort = MIDIPortRef()
    private var outPortRef = MIDIPortRef()
    private var virtuals: [String: (source: MIDIEndpointRef, destination: MIDIEndpointRef)] = [:]
    private var connected: [MIDIEndpointRef: MIDIUniqueID] = [:]
    private let clock: MIDIClockSender
    private var loggedTempo: [MIDIUniqueID: Double] = [:]

    init(log: LogStore, activity: ActivityStore, mtc: MTCReceiver) {
        self.log = log
        self.activity = activity
        router = MIDIRouter(log: log, activity: activity, mtc: mtc)
        virtualNames = (Defaults.store.array(forKey: "midi.virtualPorts") as? [String]) ?? ["CableCheck"]
        disabledInputs = Set((Defaults.store.array(forKey: "midi.disabledInputs") as? [String]) ?? [])
        outPort = MIDIUniqueID(truncatingIfNeeded: Defaults.int("midi.outPort", default: 0))
        clock = MIDIClockSender(activity: activity)
        clockBPM = min(300, max(20, Defaults.double("midi.clockBPM", default: 120)))
        showDevice = min(127, max(0, Defaults.int("midi.showDevice", default: 127)))
        mscFormat = UInt8(clamping: Defaults.int("midi.mscFormat", default: 0x7F))
        mscCue = Defaults.string("midi.mscCue") ?? "1"
        mscList = Defaults.string("midi.mscList") ?? ""

        var status = MIDIClientCreateWithBlock("CableCheck" as CFString, &client) { [weak self] _ in
            Task { @MainActor in self?.refreshPorts() }
        }
        guard status == noErr else {
            errorText = "CoreMIDI is not available (error \(status))"
            log.log(.midi, "CoreMIDI client failed: \(status)")
            return
        }
        let router = self.router
        status = MIDIInputPortCreateWithProtocol(client, "CableCheck In" as CFString, ._1_0, &inPort) { list, refCon in
            router.receive(list, uid: MIDIUniqueID(truncatingIfNeeded: Int(bitPattern: refCon)))
        }
        if status != noErr { log.log(.midi, "Input port failed: \(status)") }
        status = MIDIOutputPortCreate(client, "CableCheck Out" as CFString, &outPortRef)
        if status != noErr { log.log(.midi, "Output port failed: \(status)") }

        for name in virtualNames { createVirtual(name) }
        refreshPorts()
    }

    // MARK: Ports

    private static func name(_ endpoint: MIDIEndpointRef) -> String {
        var value: Unmanaged<CFString>?
        MIDIObjectGetStringProperty(endpoint, kMIDIPropertyDisplayName, &value)
        return (value?.takeRetainedValue() as String?) ?? "Port \(endpoint)"
    }

    private static func uniqueID(_ endpoint: MIDIEndpointRef) -> MIDIUniqueID {
        var value: Int32 = 0
        MIDIObjectGetIntegerProperty(endpoint, kMIDIPropertyUniqueID, &value)
        return value
    }

    private func refreshPorts() {
        guard client != 0 else { return }
        let ownSources = Set(virtuals.values.map(\.source))
        let ownDestinations = Set(virtuals.values.map(\.destination))

        var ins: [MIDIPort] = []
        for index in 0..<MIDIGetNumberOfSources() {
            let endpoint = MIDIGetSource(index)
            guard endpoint != 0, !ownSources.contains(endpoint) else { continue }
            ins.append(MIDIPort(id: Self.uniqueID(endpoint), name: Self.name(endpoint), endpoint: endpoint, isVirtual: false))
        }
        var outs: [MIDIPort] = []
        for index in 0..<MIDIGetNumberOfDestinations() {
            let endpoint = MIDIGetDestination(index)
            guard endpoint != 0, !ownDestinations.contains(endpoint) else { continue }
            outs.append(MIDIPort(id: Self.uniqueID(endpoint), name: Self.name(endpoint), endpoint: endpoint, isVirtual: false))
        }
        for name in virtualNames {
            guard let pair = virtuals[name] else { continue }
            ins.append(MIDIPort(id: Self.uniqueID(pair.destination), name: name, endpoint: pair.destination, isVirtual: true))
            outs.append(MIDIPort(id: Self.uniqueID(pair.source), name: name, endpoint: pair.source, isVirtual: true))
        }

        let previousInputs = Set(inputs.map(\.name))
        let previousOutputs = Set(outputs.map(\.name))
        for port in ins where !previousInputs.contains(port.name) {
            log.log(.midi, .input, source: port.name, port.isVirtual ? "Virtual port ready" : "Port connected")
        }
        for port in inputs where !ins.contains(where: { $0.name == port.name }) {
            log.log(.midi, .input, source: port.name, "Port removed")
        }
        for port in outs where !previousOutputs.contains(port.name) && !port.isVirtual {
            log.log(.midi, .output, source: port.name, "Port connected")
        }
        for port in outputs where !outs.contains(where: { $0.name == port.name }) && !port.isVirtual {
            log.log(.midi, .output, source: port.name, "Port removed")
        }

        // Listen to every hardware input that is not switched off.
        var wanted: [MIDIEndpointRef: MIDIUniqueID] = [:]
        for port in ins where !port.isVirtual && !disabledInputs.contains(port.name) {
            wanted[port.endpoint] = port.id
        }
        let present = Set(ins.map(\.endpoint))
        for (endpoint, _) in connected where wanted[endpoint] == nil {
            if present.contains(endpoint) { MIDIPortDisconnectSource(inPort, endpoint) }
            connected[endpoint] = nil
        }
        for (endpoint, id) in wanted where connected[endpoint] == nil {
            let refCon = UnsafeMutableRawPointer(bitPattern: UInt(UInt32(bitPattern: id)))
            if MIDIPortConnectSource(inPort, endpoint, refCon) == noErr { connected[endpoint] = id }
        }

        router.setNames(Dictionary(ins.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first }))
        inputs = ins
        outputs = outs
        // The chosen port may be unplugged, or belong to an app that is not running yet.
        // Use another one for now, but keep the choice saved and return to it when it is back.
        let chosen = MIDIUniqueID(truncatingIfNeeded: Defaults.int("midi.outPort", default: 0))
        substituting = true
        if outs.contains(where: { $0.id == chosen }) {
            if outPort != chosen { outPort = chosen }
        } else if !outs.contains(where: { $0.id == outPort }) {
            outPort = outs.first?.id ?? 0
        }
        substituting = false
        refreshClock()
        onPortsChanged?()
    }

    func isEnabled(_ port: MIDIPort) -> Bool {
        port.isVirtual || !disabledInputs.contains(port.name)
    }

    func setEnabled(_ port: MIDIPort, _ enabled: Bool) {
        guard !port.isVirtual else { return }
        if enabled { disabledInputs.remove(port.name) } else { disabledInputs.insert(port.name) }
        Defaults.set(Array(disabledInputs), "midi.disabledInputs")
        log.log(.midi, .input, source: port.name, enabled ? "Listening" : "Muted")
        refreshPorts()
    }

    // MARK: Virtual ports

    private func createVirtual(_ name: String) {
        guard client != 0, virtuals[name] == nil else { return }
        var source = MIDIEndpointRef()
        var destination = MIDIEndpointRef()
        let router = self.router
        let box = UniqueIDBox()
        let sourceStatus = MIDISourceCreateWithProtocol(client, name as CFString, ._1_0, &source)
        let destinationStatus = MIDIDestinationCreateWithProtocol(client, name as CFString, ._1_0, &destination) { list, _ in
            router.receive(list, uid: box.value)
        }
        guard sourceStatus == noErr, destinationStatus == noErr else {
            if source != 0 { MIDIEndpointDispose(source) }
            if destination != 0 { MIDIEndpointDispose(destination) }
            log.log(.midi, source: name, "Could not create virtual port (\(sourceStatus), \(destinationStatus))")
            return
        }
        // Keep the IDs stable so other apps find the port again after a relaunch.
        for (endpoint, key) in [(source, "midi.virtualID.\(name).out"), (destination, "midi.virtualID.\(name).in")] {
            let saved = Defaults.int(key, default: 0)
            if saved != 0 {
                // If the ID is taken, for example by a second copy of this app, the port keeps
                // a temporary one for this session and the saved ID stays as it is.
                MIDIObjectSetIntegerProperty(endpoint, kMIDIPropertyUniqueID, Int32(truncatingIfNeeded: saved))
            } else {
                Defaults.set(Int(Self.uniqueID(endpoint)), key)
            }
        }
        box.value = Self.uniqueID(destination)
        virtuals[name] = (source, destination)
    }

    func addVirtualPort(_ rawName: String) {
        let name = rawName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !virtualNames.contains(name) else { return }
        createVirtual(name)
        guard virtuals[name] != nil else { return }
        virtualNames.append(name)
        Defaults.set(virtualNames, "midi.virtualPorts")
        refreshPorts()
    }

    func removeVirtualPort(_ name: String) {
        guard let pair = virtuals.removeValue(forKey: name) else { return }
        MIDIEndpointDispose(pair.source)
        MIDIEndpointDispose(pair.destination)
        virtualNames.removeAll { $0 == name }
        Defaults.set(virtualNames, "midi.virtualPorts")
        log.log(.midi, source: name, "Virtual port removed")
        refreshPorts()
    }

    // MARK: Sending

    private nonisolated static func sendRaw(_ bytes: [UInt8], port: MIDIPortRef, endpoint: MIDIEndpointRef, virtual: Bool) {
        let words = UMP.words(fromMIDI1: bytes)
        guard !words.isEmpty, words.count <= 64 else { return }
        var list = MIDIEventList()
        let packet = MIDIEventListInit(&list, ._1_0)
        _ = MIDIEventListAdd(&list, MemoryLayout<MIDIEventList>.size, packet, 0, words.count, words)
        if virtual {
            MIDIReceivedEventList(endpoint, &list)
        } else {
            MIDISendEventList(port, endpoint, &list)
        }
    }

    /// A closure that sends to one port from any thread, without logging.
    func rawSender(for id: MIDIUniqueID) -> (([UInt8]) -> Void)? {
        guard let port = outputs.first(where: { $0.id == id }) else { return nil }
        let portRef = outPortRef
        return { MIDIEngine.sendRaw($0, port: portRef, endpoint: port.endpoint, virtual: port.isVirtual) }
    }

    func send(_ bytes: [UInt8]) {
        guard let port = outputs.first(where: { $0.id == outPort }) else { return }
        MIDIEngine.sendRaw(bytes, port: outPortRef, endpoint: port.endpoint, virtual: port.isVirtual)
        log.log(.midi, .output, source: port.name, MIDIText.describe(bytes))
        activity.mark(.midi, output: true)
    }

    private var statusChannel: UInt8 { UInt8(max(1, min(16, channel)) - 1) }

    func noteOn() { send([0x90 | statusChannel, UInt8(note & 0x7F), UInt8(max(1, velocity) & 0x7F)]) }
    func noteOff() { send([0x80 | statusChannel, UInt8(note & 0x7F), 0]) }
    func sendCC() { send([0xB0 | statusChannel, UInt8(ccNumber & 0x7F), UInt8(ccValue & 0x7F)]) }
    func sendProgram() { send([0xC0 | statusChannel, UInt8(program & 0x7F)]) }

    // MARK: Show control

    func sendMSC(_ command: MSCCommand) {
        send(ShowControl.msc(command, device: UInt8(showDevice & 0x7F), format: mscFormat, cue: mscCue, list: mscList))
    }

    func sendMMC(_ command: MMCCommand) {
        send(ShowControl.mmc(command, device: UInt8(showDevice & 0x7F)))
    }

    // MARK: Clock

    func setClockRunning(_ running: Bool) {
        guard running != clockRunning else { return }
        clockRunning = running
        refreshClock()
        guard let port = outputs.first(where: { $0.id == outPort }) else { return }
        log.log(.midi, .output, source: port.name,
                running ? String(format: "Clock on at %.1f BPM", clockBPM) : "Clock off")
    }

    private func clockBPMChanged() {
        let clamped = min(300, max(20, clockBPM))
        if clamped != clockBPM {
            clockBPM = clamped
            return
        }
        Defaults.set(clockBPM, "midi.clockBPM")
        refreshClock()
    }

    private func refreshClock() {
        clock.configure(running: clockRunning, bpm: clockBPM, send: rawSender(for: outPort))
    }

    /// Start (FA), Continue (FB) or Stop (FC).
    func sendTransport(_ status: UInt8) {
        send([status])
    }

    // MARK: Display timer

    func tick() {
        let snapshot = router.snapshot()
        if snapshot.active != activeInputs { activeInputs = snapshot.active }
        if snapshot.texts != lastMessages { lastMessages = snapshot.texts }

        // One decimal is what the clock's jitter allows.
        let measured = snapshot.tempo.mapValues { ($0 * 10).rounded() / 10 }
        if measured != tempo { tempo = measured }
        for (uid, bpm) in measured {
            let name = inputs.first { $0.id == uid }?.name ?? "Unknown"
            if let logged = loggedTempo[uid] {
                guard abs(bpm - logged) >= 1 else { continue }
                log.log(.midi, .input, source: name, String(format: "Clock tempo %.1f BPM", bpm))
            } else {
                log.log(.midi, .input, source: name, String(format: "Clock running at %.1f BPM", bpm))
            }
            loggedTempo[uid] = bpm
        }
        for uid in loggedTempo.keys where measured[uid] == nil {
            loggedTempo[uid] = nil
            log.log(.midi, .input, source: inputs.first { $0.id == uid }?.name ?? "Unknown", "Clock stopped")
        }
    }
}

private final class UniqueIDBox {
    var value: MIDIUniqueID = 0
}
