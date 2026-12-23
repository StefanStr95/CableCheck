import Foundation

/// One clock domain as it is seen on the wire. Clocks only follow masters of their own domain,
/// version and transport, so each combination is watched on its own.
public struct PTPDomainKey: Hashable, Comparable, Sendable {
    public var version: Int
    /// Straight on Ethernet instead of UDP.
    public var layer2: Bool
    public var gPTP: Bool
    public var domain: String
    /// The network interface the messages arrive on, empty when it is not known. Two networks on
    /// two interfaces each have their own master, so they must not be taken for one domain.
    public var interface: String

    public init(version: Int, layer2: Bool, gPTP: Bool, domain: String, interface: String = "") {
        self.version = version
        self.layer2 = layer2
        self.gPTP = gPTP
        self.domain = domain
        self.interface = interface
    }

    private var family: String {
        if gPTP { return "gPTP" }
        if version == 1 { return "PTPv1" }
        return layer2 ? "PTPv2 L2" : "PTPv2"
    }

    /// "PTPv1 _DFLT", "PTPv2 domain 0", "gPTP domain 0".
    public var label: String { version == 1 ? "\(family) \(domain)" : "\(family) domain \(domain)" }

    /// The label with the interface: "PTPv2 domain 0 · en0".
    public var place: String { interface.isEmpty ? label : "\(label) · \(interface)" }

    /// The same, short enough for a key.
    public var short: String { version == 1 ? "V1 \(domain)" : "\(gPTP ? "gPTP" : layer2 ? "V2 L2" : "V2") · \(domain)" }

    /// What usually speaks this way.
    public var usedBy: String {
        if gPTP { return "Milan, AVB" }
        if version == 1 { return "Dante" }
        return layer2 ? "PTP on Ethernet" : "AES67, ST 2110, Dante in AES67 mode"
    }

    private var rank: Int { version == 1 ? 0 : gPTP ? 3 : layer2 ? 2 : 1 }

    public static func < (a: PTPDomainKey, b: PTPDomainKey) -> Bool {
        if a.rank != b.rank { return a.rank < b.rank }
        if let x = Int(a.domain), let y = Int(b.domain), x != y { return x < y }
        if a.domain != b.domain { return a.domain < b.domain }
        if a.interface != b.interface { return a.interface < b.interface }
        // Never both at once in practice; only so that two different keys always have an order.
        if a.layer2 != b.layer2 { return !a.layer2 }
        return !a.gPTP && b.gPTP
    }
}

/// Something worth a line in the log.
public struct PTPEvent: Equatable, Sendable {
    public enum Kind: Sendable { case clock, sync, lost, gap, grandmaster, followUp, conflict }

    public var kind: Kind
    public var domain: PTPDomainKey
    /// The clock the line is about, empty when it is about the whole domain.
    public var clock: String
    public var text: String
    /// Something a working clock network does not do.
    public var fault: Bool
}

public struct PTPClockInfo: Identifiable, Equatable, Sendable {
    public enum Role: Int, Sendable { case master, slave, quiet }

    public var id: String
    public var clock: String
    public var port: Int
    public var host: String
    public var role: Role
    /// Heard from in the last seconds.
    public var active: Bool
    /// Sends Announce at the moment.
    public var announcing: Bool
    /// Messages a second; 0 while none arrive.
    public var syncRate: Double
    public var announceRate: Double
    public var requestRate: Double
    public var lost: Int
}

public struct PTPDomainInfo: Identifiable, Equatable, Sendable {
    public enum State: Sendable {
        /// One master sends Sync.
        case running
        /// More than one master sends Sync, and has done so for seconds.
        case conflict
        /// There was a master, and its Sync stopped.
        case lost
        /// Clocks ask for the time and nobody gives it.
        case noMaster
    }

    public var key: PTPDomainKey
    public var id: PTPDomainKey { key }
    public var state: State
    /// The clock that sends Sync here. With a boundary clock in between it is not the grandmaster.
    public var master: PTPClockInfo?
    public var masters: Int
    public var grandmaster: PTP.Grandmaster?
    public var syncLog: Int?
    public var announceLog: Int?
    public var twoStep: Bool
    public var followUpMissing: Bool
    /// Largest distance of a Sync from the even rhythm, in milliseconds, as it arrived here.
    public var jitter: Double?
    public var time: PTP.Timestamp?
    public var ptpTimescale: Bool
    public var utcOffsetValid: Bool
    public var timeTraceable: Bool
    public var frequencyTraceable: Bool
    public var clocks: [PTPClockInfo]
}

/// Follows the PTP messages of a network and works out who is master, whether Sync arrives
/// evenly and what the master says about its grandmaster. Pure logic with the time handed in.
public struct PTPMonitor: Sendable {
    /// Arrival times of one kind of message from one clock.
    private struct Arrivals: Sendable {
        private(set) var times: [Double] = []

        var last: Double? { times.last }

        /// A pause longer than `pause` starts the measurement over, so the rate is the one of now.
        mutating func add(_ time: Double, pause: Double = .infinity) {
            if let last = times.last, time - last > pause { times.removeAll(keepingCapacity: true) }
            times.append(time)
            if times.count > 17 { times.removeFirst() }
        }

        mutating func reset() { times.removeAll(keepingCapacity: true) }

        var rate: Double {
            guard times.count >= 2, let first = times.first, let last = times.last, last > first else { return 0 }
            return Double(times.count - 1) / (last - first)
        }

        /// Largest distance of one gap from the mean gap, in seconds.
        var jitter: Double? {
            guard times.count >= 6, let first = times.first, let last = times.last else { return nil }
            let mean = (last - first) / Double(times.count - 1)
            return zip(times.dropFirst(), times).map { abs($0 - $1 - mean) }.max()
        }
    }

    private struct Port: Sendable {
        var clock: String
        var number: Int
        var host: String
        var lastSeen: Double
        var lastSequence: [UInt8: UInt16] = [:]
        var lastArrival: [UInt8: Double] = [:]
        var sync = Arrivals()
        var announce = Arrivals()
        var requests = Arrivals()
        /// Since when Sync has been running without a break; nil while there is none.
        var syncSince: Double?
        var hadSync = false
        var syncLog: Int?
        var announceLog: Int?
        var twoStep = false
        var awaitingFollowUp = false
        var followUpMisses = 0
        var followUpMissing = false
        var grandmaster: PTP.Grandmaster?
        var ptpTimescale = false
        var utcOffsetValid = false
        var timeTraceable = false
        var frequencyTraceable = false
        var time: PTP.Timestamp?
        var lost = 0
        var unreportedLost = 0
        var lastLostReport = 0.0

        var name: String { number == 1 ? clock : "\(clock)#\(number)" }

        /// Seconds from one Sync to the next: as the master states it, otherwise as measured.
        var syncInterval: Double {
            if let log = syncLog, (-8...4).contains(log) { return pow(2, Double(log)) }
            return sync.rate > 0 ? 1 / sync.rate : 1
        }

        /// How long Sync may stay away before it counts as lost.
        var syncTimeout: Double { max(3, 4 * syncInterval) }

        var announceTimeout: Double {
            var interval = 2.0
            if let log = announceLog, (-4...4).contains(log) { interval = pow(2, Double(log)) }
            return max(6, 4 * interval)
        }
    }

    private struct Domain: Sendable {
        var ports: [String: Port] = [:]
        var conflict = false
        /// The clock whose values are shown: the master, or the last one after it went away.
        var shown: String?
    }

    private var domains: [PTPDomainKey: Domain] = [:]

    /// Two masters have to send side by side this long before it counts as a conflict:
    /// while masters change over, two send for a moment.
    public static let conflictDelay = 4.0
    /// The same message again within this time is a copy that came in on a second interface.
    static let copyWindow = 0.05
    static let maxDomains = 48
    static let maxClocks = 400

    public init() {}

    public mutating func clear() { domains.removeAll() }

    // MARK: Messages

    /// The domain a message belongs to.
    public static func key(for message: PTP.Message, layer2: Bool, interface: String = "") -> PTPDomainKey {
        // gPTP only exists straight on Ethernet. Over UDP the same bit of the header means something
        // else (event messages padded for hardware of version 1), and it is ordinary PTP.
        PTPDomainKey(version: message.version, layer2: layer2, gPTP: layer2 && message.gPTP,
                     domain: message.domain, interface: interface)
    }

    public mutating func receive(_ message: PTP.Message, layer2: Bool, interface: String = "",
                                 from host: String, at now: Double) -> [PTPEvent] {
        let key = PTPMonitor.key(for: message, layer2: layer2, interface: interface)
        guard domains[key] != nil || domains.count < PTPMonitor.maxDomains else { return [] }
        var domain = domains[key] ?? Domain()
        let id = "\(message.clock)#\(message.port)"
        var events: [PTPEvent] = []

        var port: Port
        if let known = domain.ports[id] {
            port = known
        } else {
            if domain.ports.count >= PTPMonitor.maxClocks {
                // The list is full. Further clocks that only ask are left out, but one that gives
                // the time always gets in, in place of the clock that has been silent the longest.
                guard message.type == .sync || message.type == .announce,
                      let silent = domain.ports
                      .filter({ $0.value.syncSince == nil && $0.key != domain.shown })
                      .min(by: { ($0.value.lastSeen, $0.key) < ($1.value.lastSeen, $1.key) })?.key
                else { return [] }
                domain.ports[silent] = nil
            }
            port = Port(clock: message.clock, number: message.port, host: host, lastSeen: now)
            events.append(PTPEvent(kind: .clock, domain: key, clock: port.name, text: "New clock at \(host)", fault: false))
        }

        // A Mac that sits on the network twice hears every multicast message twice.
        // Responses are left out: a master answers many clocks with the numbers they sent.
        let counted: Bool
        switch message.type {
        case .sync, .followUp, .announce, .delayRequest, .peerDelayRequest: counted = true
        default: counted = false
        }
        let code = message.type.code
        if counted, port.lastSequence[code] == message.sequence,
           let before = port.lastArrival[code], now - before < PTPMonitor.copyWindow { return [] }
        let previous = port.lastSequence[code]
        if counted {
            port.lastSequence[code] = message.sequence
            port.lastArrival[code] = now
        }
        port.lastSeen = now
        port.host = host

        switch message.type {
        case .sync:
            let running = port.syncSince != nil
            if running, let previous {
                let step = Int(message.sequence &- previous)
                if (2...1000).contains(step) {
                    port.lost += step - 1
                    port.unreportedLost += step - 1
                }
            }
            if running, port.awaitingFollowUp {
                port.followUpMisses += 1
                if port.followUpMisses == 3, !port.followUpMissing {
                    port.followUpMissing = true
                    events.append(PTPEvent(kind: .followUp, domain: key, clock: port.name,
                                           text: "Follow_Up missing: Sync is two-step, the exact time never follows", fault: true))
                }
            }
            port.twoStep = message.twoStep
            port.awaitingFollowUp = message.twoStep
            if !message.twoStep, let time = message.timestamp { port.time = time }
            if let log = message.logInterval { port.syncLog = log }
            if let grandmaster = message.grandmaster {
                note(grandmaster, on: &port, key: key, events: &events)
            }
            if !running {
                port.sync.reset()
                port.syncSince = now
                port.hadSync = true
                var text = "Sync running"
                if let log = port.syncLog, (-8...4).contains(log) { text += ", " + PTP.intervalText(log: log) }
                text += message.twoStep ? ", two-step" : ", one-step"
                events.append(PTPEvent(kind: .sync, domain: key, clock: port.name, text: text, fault: false))
            }
            port.sync.add(now)

        case .followUp:
            port.awaitingFollowUp = false
            port.followUpMisses = 0
            if port.followUpMissing {
                port.followUpMissing = false
                events.append(PTPEvent(kind: .followUp, domain: key, clock: port.name, text: "Follow_Up is back", fault: false))
            }
            if let time = message.timestamp { port.time = time }
            if port.syncLog == nil, let log = message.logInterval { port.syncLog = log }

        case .announce:
            port.announce.add(now, pause: port.announceTimeout)
            if let log = message.logInterval { port.announceLog = log }
            port.ptpTimescale = message.ptpTimescale
            port.utcOffsetValid = message.utcOffsetValid
            port.timeTraceable = message.timeTraceable
            port.frequencyTraceable = message.frequencyTraceable
            if let grandmaster = message.grandmaster {
                note(grandmaster, on: &port, key: key, events: &events)
            }

        case .delayRequest, .peerDelayRequest:
            port.requests.add(now, pause: 10)

        default:
            break
        }

        domain.ports[id] = port
        domains[key] = domain
        return events
    }

    private func note(_ grandmaster: PTP.Grandmaster, on port: inout Port, key: PTPDomainKey, events: inout [PTPEvent]) {
        defer { port.grandmaster = grandmaster }
        let quality = PTP.qualityText(grandmaster)
        guard let old = port.grandmaster else {
            events.append(PTPEvent(kind: .grandmaster, domain: key, clock: port.name,
                                   text: "Grandmaster \(grandmaster.identity): \(quality)", fault: false))
            return
        }
        guard grandmaster.differs(from: old) else { return }
        let text = old.identity != grandmaster.identity
            ? "Grandmaster changed from \(old.identity) to \(grandmaster.identity): \(quality)"
            : "Grandmaster \(grandmaster.identity) now: \(quality)"
        events.append(PTPEvent(kind: .grandmaster, domain: key, clock: port.name, text: text, fault: false))
    }

    // MARK: The clockwork around the messages

    /// Notices what did not arrive. Call a few times a second.
    public mutating func poll(at now: Double) -> [PTPEvent] {
        var events: [PTPEvent] = []
        for key in domains.keys.sorted() {
            guard var domain = domains[key] else { continue }
            for id in domain.ports.keys.sorted() {
                guard var port = domain.ports[id] else { continue }
                if port.syncSince != nil, let last = port.sync.last, now - last > port.syncTimeout {
                    port.syncSince = nil
                    port.awaitingFollowUp = false
                    port.followUpMisses = 0
                    events.append(PTPEvent(kind: .lost, domain: key, clock: port.name,
                                           text: "Sync lost: no packet for \(Int(port.syncTimeout)) seconds", fault: true))
                }
                if port.unreportedLost > 0, now - port.lastLostReport >= 1 {
                    let count = port.unreportedLost
                    events.append(PTPEvent(kind: .gap, domain: key, clock: port.name,
                                           text: count == 1 ? "1 Sync packet missing" : "\(count) Sync packets missing",
                                           fault: true))
                    port.unreportedLost = 0
                    port.lastLostReport = now
                }
                domain.ports[id] = port
            }

            let masters = domain.ports.values.filter { $0.syncSince != nil }.sorted { $0.name < $1.name }
            let rivals = PTPMonitor.rivals(among: masters)
            if rivals.count >= 2, !domain.conflict {
                domain.conflict = true
                events.append(PTPEvent(kind: .conflict, domain: key, clock: "",
                                       text: "\(rivals.count) masters send Sync on this domain: "
                                           + rivals.map(\.name).joined(separator: " and "), fault: true))
            } else if masters.count <= 1, domain.conflict {
                domain.conflict = false
                events.append(PTPEvent(kind: .conflict, domain: key, clock: "",
                                       text: masters.isEmpty ? "No master is left on this domain" : "One master on this domain again",
                                       fault: masters.isEmpty))
            }
            if let current = PTPMonitor.currentMaster(of: domain) { domain.shown = current }
            domains[key] = domain
        }
        return events
    }

    /// The masters that really sent Sync side by side for a while. A master that was replaced still
    /// counts as sending until its Sync has timed out, so only the time from the later start to
    /// the earlier last Sync is taken: an ordinary change of master overlaps for a moment only.
    private static func rivals(among masters: [Port]) -> [Port] {
        masters.filter { one in
            masters.contains { other in
                guard one.name != other.name,
                      let oneSince = one.syncSince, let otherSince = other.syncSince,
                      let oneLast = one.sync.last, let otherLast = other.sync.last else { return false }
                let needed = max(conflictDelay, 3 * max(one.syncInterval, other.syncInterval))
                return min(oneLast, otherLast) - max(oneSince, otherSince) >= needed
            }
        }
    }

    /// The master that has been sending the longest is the one the clocks follow.
    private static func currentMaster(of domain: Domain) -> String? {
        var best: (since: Double, id: String)?
        for (id, port) in domain.ports {
            guard let since = port.syncSince else { continue }
            if let found = best, (found.since, found.id) <= (since, id) { continue }
            best = (since, id)
        }
        return best?.id
    }

    // MARK: What to show

    public mutating func snapshot(at now: Double) -> [PTPDomainInfo] {
        var result: [PTPDomainInfo] = []
        for key in domains.keys.sorted() {
            guard var domain = domains[key] else { continue }
            var clocks: [PTPClockInfo] = []
            for (id, port) in domain.ports {
                let announcing = port.announce.last.map { now - $0 <= port.announceTimeout } ?? false
                let asking = port.requests.last.map { now - $0 <= 10 } ?? false
                let syncing = port.syncSince != nil
                let role: PTPClockInfo.Role = syncing || announcing ? .master : asking ? .slave : .quiet
                // Slow rates keep their decimals: "every 8 seconds" is 0.125 a second.
                func shown(_ rate: Double, _ live: Bool) -> Double {
                    guard live else { return 0 }
                    return rate >= 1 ? (rate * 10).rounded() / 10 : (rate * 10_000).rounded() / 10_000
                }
                clocks.append(PTPClockInfo(id: id, clock: port.clock, port: port.number, host: port.host, role: role,
                                           active: now - port.lastSeen <= max(10, port.announceTimeout),
                                           announcing: announcing,
                                           syncRate: shown(port.sync.rate, syncing),
                                           announceRate: shown(port.announce.rate, announcing),
                                           requestRate: shown(port.requests.rate, asking),
                                           lost: port.lost))
            }
            clocks.sort { a, b in
                if a.role != b.role { return a.role.rawValue < b.role.rawValue }
                return a.id < b.id
            }

            let masters = domain.ports.values.filter { $0.syncSince != nil }
            let current = PTPMonitor.currentMaster(of: domain)
            if let current { domain.shown = current }
            domains[key] = domain

            let state: PTPDomainInfo.State
            if domain.conflict {
                state = .conflict
            } else if current != nil {
                state = .running
            } else if domain.ports.values.contains(where: \.hadSync) {
                state = .lost
            } else {
                state = .noMaster
            }
            let port = domain.shown.flatMap { domain.ports[$0] }
            result.append(PTPDomainInfo(key: key, state: state,
                                        master: clocks.first { $0.id == domain.shown },
                                        masters: masters.count,
                                        grandmaster: port?.grandmaster,
                                        syncLog: port?.syncLog, announceLog: port?.announceLog,
                                        twoStep: port?.twoStep ?? false,
                                        followUpMissing: port?.followUpMissing ?? false,
                                        jitter: current == nil ? nil : port?.sync.jitter.map { ($0 * 10_000).rounded() / 10 },
                                        time: port?.time,
                                        ptpTimescale: port?.ptpTimescale ?? false,
                                        utcOffsetValid: port?.utcOffsetValid ?? false,
                                        timeTraceable: port?.timeTraceable ?? false,
                                        frequencyTraceable: port?.frequencyTraceable ?? false,
                                        clocks: clocks))
        }
        return result
    }
}
