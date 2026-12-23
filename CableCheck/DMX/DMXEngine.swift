import CableCheckCore
import SwiftUI

enum DMXProtocol: String, CaseIterable, Identifiable, Codable, Hashable {
    case artnet, sacn

    var id: String { rawValue }
    /// As printed on keys.
    var label: String { self == .artnet ? "ART-NET" : "sACN" }
    var name: String { self == .artnet ? "Art-Net" : "sACN" }
    var universes: ClosedRange<Int> { self == .artnet ? 0...ArtNet.maxUniverse : 1...SACN.maxUniverse }
}

struct DMXStreamKey: Hashable {
    let proto: DMXProtocol
    let universe: Int

    /// Name of the connection in the log.
    var source: String { "\(proto.name) U\(universe)" }
}

/// What is known about one received universe.
struct DMXStreamInfo: Identifiable, Equatable {
    let key: DMXStreamKey
    var sender = ""
    /// Source name, sACN only.
    var name = ""
    /// sACN only.
    var priority: Int?
    var channels = 0
    var packetsPerSecond = 0.0
    var active = false
    /// Senders seen on this universe in the last seconds. More than one is usually a fault.
    var sources = 1

    var id: DMXStreamKey { key }
}

/// Receive side. Called on the socket queues; everything it touches is locked.
final class DMXInbox {
    /// Seconds without a packet after which a universe counts as lost.
    static let timeout = 3.0

    private struct Stream {
        var levels = [UInt8](repeating: 0, count: 512)
        var channels = 0
        var sender = ""
        var name = ""
        var priority: Int?
        var times: [UInt64] = []
        var senders: [String: UInt64] = [:]
        var warnedSources = 1
        var active = false
        var lastHost: UInt64 = 0
        /// Levels at the time of the last log line about changes.
        var logged = [UInt8](repeating: 0, count: 512)
        var lastLog: UInt64 = 0
    }

    private let lock = UnfairLock()
    private var streams: [DMXStreamKey: Stream] = [:]
    private var announced = Set<String>()
    private var localAddresses = Set<String>()
    private var logChanges = true
    private let log: LogStore
    private let activity: ActivityStore
    private let timecode: ArtTimecodeReceiver

    init(log: LogStore, activity: ActivityStore, timecode: ArtTimecodeReceiver) {
        self.log = log
        self.activity = activity
        self.timecode = timecode
    }

    func setLogChanges(_ enabled: Bool) {
        lock.withLock { logChanges = enabled }
    }

    func setLocalAddresses(_ addresses: Set<String>) {
        lock.withLock { localAddresses = addresses }
    }

    private static func address(_ sender: String) -> String {
        String(sender.prefix { $0 != ":" })
    }

    func receivedArtNet(_ data: Data, from sender: String) {
        let address = DMXInbox.address(sender)
        guard let packet = ArtNet.parse(data) else {
            log.log(.dmx, .input, source: "Art-Net", "Not Art-Net: \(data.count) bytes from \(address)")
            return
        }
        switch packet {
        case let .dmx(universe, _, levels):
            received(DMXStreamKey(proto: .artnet, universe: universe), levels: levels, address: address,
                     name: "", priority: nil, terminated: false)
        case let .timecode(value, rateCode):
            timecode.received(value, rateCode: rateCode, host: HostTime.now(), sender: address)
        case .poll:
            announceOnce("poll " + address, "A controller at \(address) is looking for nodes (ArtPoll)", skipLocal: address)
        case let .pollReply(name):
            announceOnce("node " + address, "Node at \(address)" + (name.isEmpty ? "" : ": \(name)"), skipLocal: address)
        case .other:
            break
        }
    }

    private func announceOnce(_ key: String, _ text: String, skipLocal address: String) {
        let isNew: Bool = lock.withLock {
            guard !localAddresses.contains(address), announced.count < 500 else { return false }
            return announced.insert(key).inserted
        }
        if isNew { log.log(.dmx, .input, source: "Art-Net", text) }
    }

    func receivedSACN(_ data: Data, from sender: String) {
        // Other packet types share the port, universe discovery for one; only DMX levels are shown.
        guard let packet = SACN.parse(data), packet.startCode == 0 else { return }
        received(DMXStreamKey(proto: .sacn, universe: packet.universe), levels: packet.data,
                 address: DMXInbox.address(sender), name: packet.sourceName,
                 priority: Int(packet.priority), terminated: packet.terminated)
    }

    private func received(_ key: DMXStreamKey, levels: [UInt8], address: String, name: String,
                          priority: Int?, terminated: Bool) {
        let now = HostTime.now()
        activity.mark(.dmx, output: false)
        var lines: [String] = []
        lock.withLock {
            var stream = streams[key] ?? Stream()
            let count = min(512, levels.count)
            var next = [UInt8](repeating: 0, count: 512)
            next.replaceSubrange(0..<count, with: levels[0..<count])

            if terminated {
                if stream.active { lines.append("Stream ended by the source") }
                stream.active = false
                stream.times = []
                streams[key] = stream
                return
            }
            if !stream.active {
                stream.active = true
                stream.times = []
                stream.senders = [:]
                stream.warnedSources = 1
                stream.logged = next
                stream.lastLog = now
                lines.append("Receiving \(count) channels from \(address)" + (name.isEmpty ? "" : " (\(name))"))
            } else if logChanges, next != stream.logged {
                // A few channels are listed up to five times a second. A whole look that moves,
                // a running effect for one, gets one line a second so it does not flood the log.
                let changed = zip(stream.logged, next).reduce(0) { $0 + ($1.0 == $1.1 ? 0 : 1) }
                if HostTime.elapsed(from: stream.lastLog, to: now) >= (changed > 8 ? 1.0 : 0.2) {
                    lines.append(DMXInbox.changes(from: stream.logged, to: next))
                    stream.logged = next
                    stream.lastLog = now
                }
            }

            stream.senders[address] = now
            stream.senders = stream.senders.filter { HostTime.elapsed(from: $0.value, to: now) < DMXInbox.timeout }
            if stream.senders.count > stream.warnedSources {
                lines.append("\(stream.senders.count) sources on this universe: " + stream.senders.keys.sorted().joined(separator: ", "))
            }
            stream.warnedSources = stream.senders.count

            stream.levels = next
            stream.channels = count
            stream.sender = address
            stream.name = name
            stream.priority = priority
            stream.lastHost = now
            stream.times.append(now)
            if stream.times.count > 45 { stream.times.removeFirst() }
            streams[key] = stream
        }
        for line in lines { log.log(.dmx, .input, source: key.source, line) }
    }

    static func changes(from old: [UInt8], to new: [UInt8]) -> String {
        let changed = (0..<min(old.count, new.count)).filter { old[$0] != new[$0] }
        if changed.count <= 8 {
            return changed.map { "Ch \($0 + 1) = \(new[$0])" }.joined(separator: "   ")
        }
        return "\(changed.count) channels changed, Ch \(changed[0] + 1) to \(changed[changed.count - 1] + 1)"
    }

    /// Marks universes without packets as lost. Main thread, from the display timer.
    func expire() {
        let now = HostTime.now()
        var lost: [DMXStreamKey] = []
        lock.withLock {
            for (key, stream) in streams where stream.active && HostTime.elapsed(from: stream.lastHost, to: now) > DMXInbox.timeout {
                streams[key]?.active = false
                streams[key]?.times = []
                lost.append(key)
            }
        }
        for key in lost { log.log(.dmx, .input, source: key.source, "Lost: no packet for \(Int(DMXInbox.timeout)) seconds") }
    }

    func snapshot(selected: DMXStreamKey?) -> (streams: [DMXStreamInfo], levels: [UInt8]) {
        lock.withLock {
            var infos: [DMXStreamInfo] = []
            for (key, stream) in streams {
                var info = DMXStreamInfo(key: key)
                info.sender = stream.sender
                info.name = stream.name
                info.priority = stream.priority
                info.channels = stream.channels
                info.active = stream.active
                info.sources = max(1, stream.senders.count)
                if stream.times.count >= 5, let first = stream.times.first, let last = stream.times.last, last > first {
                    info.packetsPerSecond = Double(stream.times.count - 1) / HostTime.seconds(last - first)
                }
                infos.append(info)
            }
            infos.sort { ($0.key.proto.rawValue, $0.key.universe) < ($1.key.proto.rawValue, $1.key.universe) }
            let levels = selected.flatMap { streams[$0] }.map { Array($0.levels[0..<$0.channels]) } ?? []
            return (infos, levels)
        }
    }

    func clear() {
        lock.withLock {
            streams.removeAll()
            announced.removeAll()
        }
    }

    /// Lets nodes and controllers that were already reported be reported again.
    func clearAnnouncements() {
        lock.withLock { announced.removeAll() }
    }
}

/// Sends one universe 40 times a second from its own queue.
final class DMXOutput {
    struct Config: Equatable {
        var enabled = false
        var proto = DMXProtocol.artnet
        var universe = 0
        /// Empty sends to everyone: broadcast for Art-Net, the universe's multicast group for sACN.
        var target = ""
    }

    static let packetsPerSecond = 40

    private let queue = DispatchQueue(label: "cablecheck.dmx.out", qos: .userInitiated)
    private var config = Config()
    private var levels = [UInt8](repeating: 0, count: 512)
    private var sequence: UInt8 = 0
    private var timer: DispatchSourceTimer?
    private let artnet: UDPSocket
    private let sacn: UDPSocket
    private let artnetPort: UInt16
    private let sacnPort: UInt16
    private let cid: [UInt8]
    private let activity: ActivityStore

    init(artnet: UDPSocket, sacn: UDPSocket, artnetPort: UInt16, sacnPort: UInt16, cid: [UInt8], activity: ActivityStore) {
        self.artnet = artnet
        self.sacn = sacn
        self.artnetPort = artnetPort
        self.sacnPort = sacnPort
        self.cid = cid
        self.activity = activity
    }

    func update(_ next: Config, levels nextLevels: [UInt8]) {
        queue.async { [self] in
            let previous = config
            // A sACN receiver holds the last look for a while unless the source says it is leaving.
            if previous.enabled, previous.proto == .sacn, !next.enabled || next.proto != .sacn
                || next.universe != previous.universe || next.target != previous.target {
                for _ in 0..<3 { send(previous, terminated: true) }
            }
            config = next
            levels = nextLevels
            if next.enabled, timer == nil {
                let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
                timer.schedule(deadline: .now(), repeating: .milliseconds(1000 / DMXOutput.packetsPerSecond), leeway: .milliseconds(1))
                timer.setEventHandler { [weak self] in
                    guard let self else { return }
                    self.send(self.config, terminated: false)
                }
                timer.resume()
                self.timer = timer
            } else if !next.enabled, let running = timer {
                running.cancel()
                timer = nil
            }
        }
    }

    private func send(_ config: Config, terminated: Bool) {
        sequence &+= 1
        switch config.proto {
        case .artnet:
            // Sequence 0 would switch off the receiver's ordering check.
            if sequence == 0 { sequence = 1 }
            let packet = ArtNet.dmx(universe: config.universe, sequence: sequence, data: levels)
            if config.target.isEmpty {
                artnet.sendBroadcast(packet, port: artnetPort)
            } else {
                artnet.send(packet, host: config.target, port: artnetPort)
            }
        case .sacn:
            let packet = SACN.data(universe: config.universe, sequence: sequence, sourceName: "CableCheck",
                                   cid: cid, data: levels, terminated: terminated)
            if config.target.isEmpty {
                sacn.sendMulticast(packet, group: SACN.multicastGroup(universe: config.universe), port: sacnPort)
            } else {
                sacn.send(packet, host: config.target, port: sacnPort)
            }
        }
        activity.mark(.dmx, output: true)
    }
}

struct DMXFader: Identifiable, Codable, Equatable {
    var id = UUID()
    /// 1...512
    var channel: Int
}

/// Art-Net and sACN: monitor for received universes, and a small console for one outgoing universe.
@MainActor
final class DMXEngine: ObservableObject {
    // Input
    @Published private(set) var artnetError: String?
    @Published private(set) var sacnError: String?
    @Published var sacnUniversesText: String
    @Published private(set) var streams: [DMXStreamInfo] = []
    @Published var selected: DMXStreamKey?
    @Published private(set) var levels: [UInt8] = []
    @Published var logChanges: Bool { didSet { Defaults.set(logChanges, "dmx.logChanges"); inbox.setLogChanges(logChanges) } }
    @Published private(set) var localAddresses: [String] = []

    // Output. Always off after a start: nothing is sent into a lighting network unasked.
    @Published private(set) var outEnabled = false
    @Published var outProtocol: DMXProtocol { didSet { Defaults.set(outProtocol.rawValue, "dmx.outProtocol"); outputChanged() } }
    @Published var artnetUniverse: Int { didSet { Defaults.set(artnetUniverse, "dmx.artnetUniverse"); outputChanged() } }
    @Published var sacnUniverse: Int { didSet { Defaults.set(sacnUniverse, "dmx.sacnUniverse"); outputChanged() } }
    @Published var outTarget: String
    @Published private(set) var faders: [DMXFader]
    /// Level 0...255 of each fader.
    @Published private(set) var faderLevels: [UUID: Int] = [:]
    /// Level of every channel that has no fader.
    @Published var othersLevel = 0 { didSet { if othersLevel != oldValue { othersChanged() } } }
    /// One channel held at full, to find out what is patched where.
    @Published private(set) var walkChannel: Int?

    /// The Art-Net socket. Timecode goes out through it as well.
    nonisolated let artnetSocket = UDPSocket(label: "cablecheck.artnet")
    nonisolated let artnetPort: UInt16
    let sacnPort: UInt16

    private let log: LogStore
    private let activity: ActivityStore
    private let sacnSocket = UDPSocket(label: "cablecheck.sacn")
    private let inbox: DMXInbox
    private let output: DMXOutput
    /// The target that is in use. The text field may hold another one until Return is pressed.
    @Published private(set) var appliedTarget = ""
    private var sacnUniverses: [Int] = []
    private var ticks = 0

    init(log: LogStore, activity: ActivityStore, timecode: ArtTimecodeReceiver) {
        self.log = log
        self.activity = activity
        inbox = DMXInbox(log: log, activity: activity, timecode: timecode)
        // The ports are fixed by the protocols; the settings only exist for testing on one machine.
        artnetPort = UInt16(clamping: Defaults.int("dmx.artnetPort", default: Int(ArtNet.port)))
        sacnPort = UInt16(clamping: Defaults.int("dmx.sacnPort", default: Int(SACN.port)))

        sacnUniversesText = Defaults.string("dmx.sacnUniverses") ?? "1-16"
        let logChanges = Defaults.bool("dmx.logChanges", default: true)
        self.logChanges = logChanges
        outProtocol = DMXProtocol(rawValue: Defaults.string("dmx.outProtocol") ?? "") ?? .artnet
        artnetUniverse = min(ArtNet.maxUniverse, max(0, Defaults.int("dmx.artnetUniverse", default: 0)))
        sacnUniverse = min(SACN.maxUniverse, max(1, Defaults.int("dmx.sacnUniverse", default: 1)))
        let target = Defaults.string("dmx.outTarget") ?? ""
        outTarget = target
        appliedTarget = target
        if let data = Defaults.store.data(forKey: "dmx.faders"),
           let saved = try? JSONDecoder().decode([DMXFader].self, from: data) {
            faders = saved
        } else {
            faders = (1...8).map { DMXFader(channel: $0) }
        }

        var cid = [UInt8](repeating: 0, count: 16)
        if let saved = Defaults.store.data(forKey: "dmx.cid"), saved.count == 16 {
            cid = [UInt8](saved)
        } else {
            withUnsafeBytes(of: UUID().uuid) { cid = Array($0) }
            Defaults.set(Data(cid), "dmx.cid")
        }
        output = DMXOutput(artnet: artnetSocket, sacn: sacnSocket, artnetPort: artnetPort, sacnPort: sacnPort,
                           cid: cid, activity: activity)
        inbox.setLogChanges(logChanges)

        artnetSocket.onReceive = { [inbox] data, sender in inbox.receivedArtNet(data, from: sender) }
        artnetSocket.onError = { [log] text in log.log(.dmx, .output, source: "Art-Net", text) }
        sacnSocket.onReceive = { [inbox] data, sender in inbox.receivedSACN(data, from: sender) }
        sacnSocket.onError = { [log] text in log.log(.dmx, .output, source: "sACN", text) }
        openSockets()
        applyUniverses(save: false)
    }

    // MARK: Input

    private func openSockets() {
        artnetError = artnetSocket.open(port: artnetPort, shared: true)
        if let artnetError {
            log.log(.dmx, .input, source: "Art-Net", "Cannot listen on port \(artnetPort): \(artnetError)")
        } else {
            log.log(.dmx, .input, source: "Art-Net", "Listening on port \(artnetPort)")
        }
        sacnError = sacnSocket.open(port: sacnPort, shared: true)
        if let sacnError {
            log.log(.dmx, .input, source: "sACN", "Cannot listen on port \(sacnPort): \(sacnError)")
        }
        refreshLocalAddresses()
    }

    private func refreshLocalAddresses() {
        let interfaces = NetInterface.all()
        let shown = interfaces.filter { !$0.isLoopback }.map { "\($0.addressText) (\($0.name))" }
        if shown != localAddresses { localAddresses = shown }
        inbox.setLocalAddresses(Set(interfaces.map(\.addressText)))
    }

    /// Joins the multicast groups of the universes in the text field.
    func applyUniverses(save: Bool = true) {
        sacnUniverses = UniverseList.parse(sacnUniversesText, range: 1...SACN.maxUniverse)
        sacnUniversesText = UniverseList.text(sacnUniverses)
        if save { Defaults.set(sacnUniversesText, "dmx.sacnUniverses") }
        sacnSocket.setMulticastGroups(sacnUniverses.map { SACN.multicastGroup(universe: $0) })
        if sacnError == nil {
            log.log(.dmx, .input, source: "sACN",
                    "Listening on port \(sacnPort), multicast for " +
                    (sacnUniverses.isEmpty ? "no universe" : "universe \(sacnUniversesText)"))
        }
    }

    /// Asks every Art-Net node on the network to report itself. The answers appear in the log.
    func findNodes() {
        let poll = Data(Array("Art-Net".utf8) + [0, 0x00, 0x20, 0, 14, 0, 0])
        artnetSocket.sendBroadcast(poll, port: artnetPort)
        inbox.clearAnnouncements()
        log.log(.dmx, .output, source: "Art-Net", "ArtPoll sent: nodes that answer are listed here")
        activity.mark(.dmx, output: true)
    }

    func clearInput() {
        inbox.clear()
        selected = nil
        streams = []
        levels = []
    }

    func isLocal(_ address: String) -> Bool {
        address == "127.0.0.1" || localAddresses.contains { $0.hasPrefix(address + " ") }
    }

    // MARK: Output

    var outUniverse: Int {
        get { outProtocol == .artnet ? artnetUniverse : sacnUniverse }
        set {
            let clamped = min(outProtocol.universes.upperBound, max(outProtocol.universes.lowerBound, newValue))
            if outProtocol == .artnet { artnetUniverse = clamped } else { sacnUniverse = clamped }
        }
    }

    private var outKey: DMXStreamKey { DMXStreamKey(proto: outProtocol, universe: outUniverse) }

    private var targetText: String {
        appliedTarget.isEmpty ? (outProtocol == .artnet ? "broadcast" : "multicast") : appliedTarget
    }

    func setOutEnabled(_ enabled: Bool) {
        guard enabled != outEnabled else { return }
        outEnabled = enabled
        push()
        log.log(.dmx, .output, source: outKey.source,
                enabled ? "Sending to \(targetText), \(DMXOutput.packetsPerSecond) packets a second" : "Stopped")
    }

    func applyTarget() {
        let target = outTarget.trimmingCharacters(in: .whitespaces)
        outTarget = target
        guard target != appliedTarget else { return }
        appliedTarget = target
        Defaults.set(target, "dmx.outTarget")
        outputChanged()
    }

    private func outputChanged() {
        push()
        if outEnabled {
            log.log(.dmx, .output, source: outKey.source, "Sending to \(targetText)")
        }
    }

    private func frame() -> [UInt8] {
        var frame = [UInt8](repeating: UInt8(clamping: othersLevel), count: 512)
        for fader in faders where (1...512).contains(fader.channel) {
            frame[fader.channel - 1] = UInt8(clamping: faderLevels[fader.id] ?? 0)
        }
        if let walkChannel, (1...512).contains(walkChannel) { frame[walkChannel - 1] = 255 }
        return frame
    }

    private func push() {
        output.update(DMXOutput.Config(enabled: outEnabled, proto: outProtocol, universe: outUniverse, target: appliedTarget),
                      levels: frame())
    }

    private func logLevel(_ text: String) {
        guard outEnabled else { return }
        log.log(.dmx, .output, source: outKey.source, text)
    }

    func level(_ id: UUID) -> Int {
        faderLevels[id] ?? 0
    }

    func setLevel(_ id: UUID, _ level: Int) {
        guard let fader = faders.first(where: { $0.id == id }) else { return }
        let clamped = min(255, max(0, level))
        guard faderLevels[id] ?? 0 != clamped else { return }
        faderLevels[id] = clamped
        push()
        logLevel("Ch \(fader.channel) = \(clamped)")
    }

    func setChannel(_ id: UUID, _ channel: Int) {
        guard let index = faders.firstIndex(where: { $0.id == id }) else { return }
        faders[index].channel = min(512, max(1, channel))
        saveFaders()
        push()
    }

    func addFader() {
        let next = min(512, (faders.map(\.channel).max() ?? 0) + 1)
        faders.append(DMXFader(channel: next))
        saveFaders()
        push()
    }

    func removeLastFader() {
        guard let last = faders.popLast() else { return }
        faderLevels[last.id] = nil
        saveFaders()
        push()
    }

    private func saveFaders() {
        if let data = try? JSONEncoder().encode(faders) { Defaults.set(data, "dmx.faders") }
    }

    private func othersChanged() {
        othersLevel = min(255, max(0, othersLevel))
        push()
        logLevel("All channels without a fader = \(othersLevel)")
    }

    /// Moves the channel that is held at full one step. `nil` ends the walk.
    func walk(_ step: Int?) {
        if let step {
            let current = walkChannel ?? (step > 0 ? 0 : 513)
            walkChannel = (current - 1 + step + 512) % 512 + 1
        } else {
            walkChannel = nil
        }
        push()
        logLevel(walkChannel.map { "Walk: Ch \($0) = 255" } ?? "Walk off")
    }

    /// Everything to zero. The output keeps sending.
    func blackout() {
        faderLevels = [:]
        walkChannel = nil
        if othersLevel != 0 { othersLevel = 0 }
        push()
        logLevel("Blackout: all 512 channels = 0")
    }

    var anythingUp: Bool {
        walkChannel != nil || othersLevel > 0 || faderLevels.values.contains { $0 > 0 }
    }

    // MARK: Display timer

    func tick() {
        ticks += 1
        inbox.expire()
        if ticks % 150 == 0 {
            // A network that came up later: show it and listen there as well.
            refreshLocalAddresses()
            sacnSocket.setMulticastGroups(sacnUniverses.map { SACN.multicastGroup(universe: $0) })
        }
        var snapshot = inbox.snapshot(selected: selected)
        if selected == nil || !snapshot.streams.contains(where: { $0.key == selected }) {
            if let first = snapshot.streams.first(where: \.active) ?? snapshot.streams.first {
                selected = first.key
                snapshot = inbox.snapshot(selected: selected)
            }
        }
        // The rate wobbles a little from tick to tick; whole numbers keep the display calm.
        for index in snapshot.streams.indices {
            snapshot.streams[index].packetsPerSecond = snapshot.streams[index].packetsPerSecond.rounded()
        }
        if snapshot.streams != streams { streams = snapshot.streams }
        if snapshot.levels != levels { levels = snapshot.levels }
    }
}
