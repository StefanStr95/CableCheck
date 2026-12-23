import CableCheckCore
import Foundation

/// Takes the PTP messages from the network threads and keeps the picture of the clocks.
final class PTPInbox {
    private let log: LogStore
    private let activity: ActivityStore
    private let ports: [UInt16]
    private let lock = UnfairLock()
    private var monitor = PTPMonitor()
    private var logPackets = false

    init(log: LogStore, activity: ActivityStore, ports: [UInt16]) {
        self.log = log
        self.activity = activity
        self.ports = ports
    }

    func setLogPackets(_ on: Bool) { lock.withLock { logPackets = on } }

    func clear() { lock.withLock { monitor.clear() } }

    /// A message from a UDP socket. `sender` is "address:port".
    func received(_ data: Data, from sender: String, interface: String) {
        guard let message = PTP.parse(data) else { return }
        let host = sender.lastIndex(of: ":").map { String(sender[..<$0]) } ?? sender
        take(message, layer2: false, interface: interface, host: host)
    }

    /// A whole Ethernet frame captured on `interface`.
    func receivedFrame(_ frame: Data, interface: String) {
        guard let found = PTP.captured(fromEthernetFrame: frame, ports: ports),
              let message = PTP.parse(found.message) else { return }
        // VLANs on one port are networks of their own, so the number belongs to the place.
        let place = found.vlan.map { "\(interface) VLAN \($0)" } ?? interface
        take(message, layer2: found.layer2, interface: place, host: found.source)
    }

    private func take(_ message: PTP.Message, layer2: Bool, interface: String, host: String) {
        let now = HostTime.seconds(HostTime.now())
        let (events, packets): ([PTPEvent], Bool) = lock.withLock {
            (monitor.receive(message, layer2: layer2, interface: interface, from: host, at: now), logPackets)
        }
        if message.type == .sync || message.type == .announce { activity.mark(.ptp, output: false) }
        write(events)
        if packets {
            let key = PTPMonitor.key(for: message, layer2: layer2, interface: interface)
            log.log(.ptp, .input, source: key.place, PTPInbox.describe(message, host: host))
        }
    }

    /// Notices what did not arrive.
    func poll() {
        let now = HostTime.seconds(HostTime.now())
        write(lock.withLock { monitor.poll(at: now) })
    }

    func snapshot() -> [PTPDomainInfo] {
        let now = HostTime.seconds(HostTime.now())
        return lock.withLock { monitor.snapshot(at: now) }
    }

    private func write(_ events: [PTPEvent]) {
        for event in events {
            log.log(.ptp, .input, source: event.domain.place,
                    event.clock.isEmpty ? event.text : "\(event.text)   \(event.clock)")
        }
    }

    private static func describe(_ message: PTP.Message, host: String) -> String {
        var parts = [message.type.label.padding(toLength: 10, withPad: " ", startingAt: 0), "seq \(message.sequence)"]
        switch message.type {
        case .sync:
            parts.append(message.twoStep ? "two-step" : "one-step")
            if !message.twoStep, let time = message.timestamp { parts.append("time \(time.seconds).\(String(format: "%09d", time.nanoseconds))") }
        case .followUp:
            if let time = message.timestamp { parts.append("time \(time.seconds).\(String(format: "%09d", time.nanoseconds))") }
        case .announce:
            if let grandmaster = message.grandmaster { parts.append("grandmaster \(grandmaster.identity)") }
        default:
            break
        }
        if message.unicast { parts.append("unicast") }
        parts.append("from \(message.clock)" + (message.port == 1 ? "" : "#\(message.port)") + " at \(host)")
        return parts.joined(separator: "  ")
    }
}

/// The network clock: listens to PTP and shows who is master. It never sends, because a
/// clock that speaks takes part in the election of the master.
@MainActor
final class PTPEngine: ObservableObject {
    /// How the messages reach the app.
    enum Source {
        /// Read from the network interfaces, beside the traffic. No port is taken, so a program on
        /// this Mac that follows the clock keeps ports 319 and 320 to itself.
        case capture
        /// Received on the two UDP ports, shared with other programs as far as they allow it.
        /// The fallback for users who may not capture; gPTP is not seen this way. Taking the ports
        /// can keep a PTP program on this Mac from getting them, so it only happens on request.
        case sockets
    }

    let source: Source
    /// True when this user may not capture, which is why the sockets are used.
    let captureDenied: Bool
    @Published private(set) var eventError: String?
    @Published private(set) var generalError: String?
    /// In sockets mode: whether the two ports are taken. Off after every start.
    @Published private(set) var listening = false
    /// Interfaces that are read, in capture mode.
    @Published private(set) var captured: [String] = []
    /// Interfaces with a link that cannot be read, each with the reason.
    @Published private(set) var unreadable: [String: String] = [:]
    @Published private(set) var domains: [PTPDomainInfo] = []
    @Published var selected: PTPDomainKey?
    /// Every message as a log line. Off after each start: a busy network sends hundreds a second.
    @Published var logPackets = false { didSet { inbox.setLogPackets(logPackets) } }
    @Published private(set) var localAddresses: [String] = []

    let eventPort: UInt16
    let generalPort: UInt16

    private let log: LogStore
    private let inbox: PTPInbox
    private let eventSocket = UDPSocket(label: "cablecheck.ptp.event")
    private let generalSocket = UDPSocket(label: "cablecheck.ptp.general")
    /// In capture mode: bound to no PTP port, it only keeps this Mac in the multicast groups,
    /// so that switches pass the messages on to it.
    private let groupSocket = UDPSocket(label: "cablecheck.ptp.groups")
    private var captures: [String: EtherCapture] = [:]
    private var hardwareAddresses: Set<String> = []
    private var ticks = 0
    private var refreshes = 0

    init(log: LogStore, activity: ActivityStore) {
        self.log = log
        // The ports are fixed by the protocol; the settings only exist for testing on one machine,
        // as does the one that turns capturing off.
        eventPort = UInt16(clamping: Defaults.int("ptp.eventPort", default: Int(PTP.eventPort)))
        generalPort = UInt16(clamping: Defaults.int("ptp.generalPort", default: Int(PTP.generalPort)))
        inbox = PTPInbox(log: log, activity: activity, ports: [eventPort, generalPort])
        let wanted = Defaults.bool("ptp.capture", default: true)
        let permitted = wanted && EtherCapture.permitted()
        source = permitted ? .capture : .sockets
        captureDenied = wanted && !permitted

        switch source {
        case .capture:
            _ = groupSocket.open(port: 0)
            log.log(.ptp, .input, source: "Network",
                    "Reading PTP beside the traffic: versions 1 and 2 on UDP ports \(eventPort) and \(generalPort), and gPTP. The ports stay free.")
        case .sockets:
            eventSocket.onReceiveOn = { [inbox] data, sender, interface in inbox.received(data, from: sender, interface: interface) }
            generalSocket.onReceiveOn = { [inbox] data, sender, interface in inbox.received(data, from: sender, interface: interface) }
            if captureDenied {
                log.log(.ptp, .input, source: "Network",
                        "PTP is off. This user may not read it beside the traffic (installing Wireshark allows that), "
                            + "so it takes UDP ports \(eventPort) and \(generalPort): LISTEN on the PTP page. gPTP (Milan, AVB) is not read.")
            }
        }
        refreshNetwork()
        // Only for testing on one machine; the app itself never saves this.
        if source == .sockets, Defaults.bool("ptp.listen", default: false) { setListening(true) }
    }

    /// In sockets mode: takes the two PTP ports, or gives them back. Off after every start, because
    /// a PTP program on this Mac that wants the ports for itself does not get them while they are taken.
    func setListening(_ on: Bool) {
        guard source == .sockets, on != listening else { return }
        listening = on
        guard on else {
            eventSocket.close()
            generalSocket.close()
            eventError = nil
            generalError = nil
            log.log(.ptp, .input, source: "UDP", "Stopped listening, ports \(eventPort) and \(generalPort) are free again")
            return
        }
        eventError = eventSocket.open(port: eventPort, shared: true, withInterface: true)
        generalError = generalSocket.open(port: generalPort, shared: true, withInterface: true)
        if let error = eventError { log.log(.ptp, .input, source: "UDP", "Cannot listen on port \(eventPort): \(error)") }
        if let error = generalError { log.log(.ptp, .input, source: "UDP", "Cannot listen on port \(generalPort): \(error)") }
        if eventError == nil, generalError == nil {
            log.log(.ptp, .input, source: "UDP", "Listening on ports \(eventPort) and \(generalPort), versions 1 and 2")
        }
        eventSocket.setMulticastGroups(PTP.multicastGroups)
        generalSocket.setMulticastGroups(PTP.multicastGroups)
    }

    /// Follows the network as cables are plugged: joins the multicast groups on new
    /// interfaces and, in capture mode, reads every interface that has a link.
    private func refreshNetwork() {
        let addresses = UDPSocket.localAddresses()
        if addresses != localAddresses { localAddresses = addresses }
        hardwareAddresses = EtherCapture.hardwareAddresses()

        guard source == .capture else {
            if listening {
                eventSocket.setMulticastGroups(PTP.multicastGroups)
                generalSocket.setMulticastGroups(PTP.multicastGroups)
            }
            return
        }
        groupSocket.setMulticastGroups(PTP.multicastGroups)
        refreshes += 1

        let wanted = EtherCapture.interfaces()
        // A capture whose interface went away is dropped, also when the name is in use again:
        // an adapter that was unplugged and put back is a new interface to the system.
        for (name, capture) in captures where !wanted.contains(name) || !capture.isAttached {
            capture.stop()
            captures[name] = nil
        }
        // An interface that cannot be read is tried again every half minute: an adapter that was
        // just plugged in may not open at once. The reason is only logged when it is a new one.
        var failed = unreadable.filter { wanted.contains($0.key) }
        let retry = refreshes % 6 == 0
        for name in wanted where captures[name] == nil && (retry || failed[name] == nil) {
            let capture = EtherCapture(interface: name)
            capture.onFrame = { [inbox] frame in inbox.receivedFrame(frame, interface: name) }
            capture.onFailure = { [weak self, weak capture] text in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.captureFailed(name, capture, text) }
                }
            }
            let reason: String?
            switch capture.start(filter: PTP.captureFilter(ports: [eventPort, generalPort])) {
            case nil:
                reason = nil
                captures[name] = capture
                log.log(.ptp, .input, source: "Network", "Reading PTP on \(name)")
            case .noPermission:
                reason = "No capture permission"
            case let .failed(text):
                reason = text
            }
            if let reason, failed[name] != reason {
                log.log(.ptp, .input, source: "Network", "PTP is not read on \(name): \(reason)")
            }
            failed[name] = reason
        }
        let names = captures.keys.sorted()
        if names != captured { captured = names }
        if failed != unreadable { unreadable = failed }
    }

    /// The interface of a running capture went away.
    private func captureFailed(_ name: String, _ capture: EtherCapture?, _ text: String) {
        guard let capture, captures[name] === capture else { return }
        capture.stop()
        captures[name] = nil
        captured = captures.keys.sorted()
        log.log(.ptp, .input, source: "Network", "Stopped reading \(name): \(text)")
    }

    func clear() {
        inbox.clear()
        domains = []
        selected = nil
    }

    /// True for an IP or Ethernet address of this Mac.
    func isLocal(_ address: String) -> Bool {
        address == "127.0.0.1" || hardwareAddresses.contains(address) || localAddresses.contains { $0.hasPrefix(address + " ") }
    }

    func tick() {
        ticks += 1
        if ticks % 3 == 0 { inbox.poll() }
        if ticks % 150 == 0 { refreshNetwork() }
        guard ticks % 6 == 0 else { return }
        let next = inbox.snapshot()
        if next != domains { domains = next }
        if selected == nil || !next.contains(where: { $0.key == selected }) {
            let first = (next.first { $0.state == .running } ?? next.first)?.key
            if first != selected { selected = first }
        }
    }
}
