import CableCheckCore
import Darwin
import SwiftUI

/// How OSC packets travel.
enum OSCTransport: String, CaseIterable, Identifiable {
    case udp
    /// TCP with SLIP framing, as OSC 1.1 describes it.
    case tcpSLIP
    /// TCP with a 4-byte size in front of each packet, as OSC 1.0 describes it.
    case tcpLength

    var id: String { rawValue }

    var label: String {
        switch self {
        case .udp: return "UDP"
        case .tcpSLIP: return "TCP SLIP"
        case .tcpLength: return "TCP 1.0"
        }
    }

    var help: String {
        switch self {
        case .udp: return "One UDP packet per message"
        case .tcpSLIP: return "TCP stream, packets separated by SLIP framing (OSC 1.1)"
        case .tcpLength: return "TCP stream, each packet behind a 4-byte size (OSC 1.0)"
        }
    }

    var framing: StreamFraming? {
        switch self {
        case .udp: return nil
        case .tcpSLIP: return .slip
        case .tcpLength: return .lengthPrefix
        }
    }
}

struct OSCControl: Identifiable, Codable, Equatable {
    enum Kind: String, Codable { case fader, button }
    enum Direction: String, Codable { case input, output }
    enum ArgumentType: String, Codable, CaseIterable { case float, int }
    enum ButtonMode: String, Codable, CaseIterable { case momentary, toggle }

    var id = UUID()
    var kind: Kind
    var direction: Direction
    var address: String
    var argumentType = ArgumentType.float
    var minValue = 0.0
    var maxValue = 1.0
    var buttonMode = ButtonMode.momentary

    /// Maps a normalised 0...1 position to the value that goes on the wire.
    func scaled(_ normalised: Double) -> Double {
        minValue + normalised * (maxValue - minValue)
    }

    func normalised(_ value: Double) -> Double {
        guard maxValue != minValue else { return 0 }
        return min(1, max(0, (value - minValue) / (maxValue - minValue)))
    }

    func argument(_ normalised: Double) -> OSCArgument {
        let value = scaled(normalised)
        return argumentType == .int ? .int(Int32(value.rounded())) : .float(Float(value))
    }
}

/// Receive side. Called on the socket queue; hands messages to the main thread in batches.
final class OSCInbox {
    private let lock = UnfairLock()
    private var messages: [OSCMessage] = []
    private var framing = StreamFraming.slip
    private var decoders: [String: StreamFraming.Decoder] = [:]
    private let log: LogStore
    private let activity: ActivityStore

    init(log: LogStore, activity: ActivityStore) {
        self.log = log
        self.activity = activity
    }

    func received(_ data: Data, from sender: String) {
        activity.mark(.osc, output: false)
        guard let decoded = try? OSCCodec.decode(data) else {
            log.log(.osc, .input, source: sender, "Not OSC: \(data.count) bytes  " + MIDIText.hex(Array(data.prefix(16))))
            return
        }
        for message in decoded {
            log.log(.osc, .input, source: sender, message.text)
        }
        lock.withLock {
            messages.append(contentsOf: decoded)
            if messages.count > 2000 { messages.removeFirst(messages.count - 2000) }
        }
    }

    /// Starts every TCP stream afresh with this framing.
    func setFraming(_ framing: StreamFraming) {
        lock.withLock {
            self.framing = framing
            decoders.removeAll()
        }
    }

    func streamClosed(_ peer: String) {
        lock.withLock { decoders[peer] = nil }
    }

    /// Bytes from a TCP connection: cut them into packets first.
    func receivedStream(_ data: Data, from peer: String) {
        let (packets, lost): ([Data], Bool) = lock.withLock {
            var decoder = decoders[peer] ?? StreamFraming.Decoder(framing)
            let hadLost = decoder.lostSync
            let packets = decoder.feed(data)
            decoders[peer] = decoder
            return (packets, decoder.lostSync && !hadLost)
        }
        if lost {
            activity.mark(.osc, output: false)
            log.log(.osc, .input, source: peer, "Data does not fit the framing: is the other side set to the same TCP mode?")
        }
        for packet in packets { received(packet, from: peer) }
    }

    func drain() -> [OSCMessage] {
        lock.withLock {
            let batch = messages
            messages.removeAll(keepingCapacity: true)
            return batch
        }
    }
}

@MainActor
final class OSCEngine: ObservableObject {
    @Published private(set) var transport: OSCTransport
    @Published var listenPort: Int
    @Published var targetHost: String
    @Published var targetPort: Int
    @Published private(set) var listening = false
    @Published private(set) var statusText = ""
    /// State of the outgoing TCP connection, and how many clients are connected to the listening port.
    @Published private(set) var tcpOut = TCPLink.OutState.off
    @Published private(set) var tcpClients = 0
    @Published private(set) var localAddresses: [String] = []
    @Published private(set) var controls: [OSCControl]
    /// Normalised 0...1 position of every control.
    @Published private(set) var values: [UUID: Double] = [:]
    /// Input control waiting to take over the address of the next incoming message.
    @Published var learning: UUID?

    private let log: LogStore
    private let activity: ActivityStore
    private let socket = UDPSocket(label: "cablecheck.osc.udp")
    private let link = TCPLink(label: "cablecheck.osc.tcp")
    private let inbox: OSCInbox
    private var pulses: [UUID: UInt64] = [:]

    init(log: LogStore, activity: ActivityStore) {
        self.log = log
        self.activity = activity
        inbox = OSCInbox(log: log, activity: activity)
        transport = OSCTransport(rawValue: Defaults.string("osc.transport") ?? "") ?? .udp
        listenPort = Defaults.int("osc.listenPort", default: 8000)
        targetHost = Defaults.string("osc.targetHost") ?? "127.0.0.1"
        targetPort = Defaults.int("osc.targetPort", default: 8000)
        if let data = Defaults.store.data(forKey: "osc.controls"),
           let saved = try? JSONDecoder().decode([OSCControl].self, from: data) {
            controls = saved
        } else {
            controls = OSCEngine.defaultControls()
        }

        socket.onReceive = { [inbox] data, sender in inbox.received(data, from: sender) }
        socket.onError = { [log] text in log.log(.osc, .output, source: "UDP", text) }
        link.onReceive = { [inbox] data, peer in inbox.receivedStream(data, from: peer) }
        link.onEvent = { [weak self, inbox] event in
            if case let .clientClosed(peer) = event { inbox.streamClosed(peer) }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.linkEvent(event) } }
        }
        applyNetwork(save: false)
    }

    private static func defaultControls() -> [OSCControl] {
        var controls: [OSCControl] = []
        for direction in [OSCControl.Direction.output, .input] {
            for index in 1...4 {
                controls.append(OSCControl(kind: .fader, direction: direction, address: "/fader/\(index)"))
            }
            for index in 1...4 {
                controls.append(OSCControl(kind: .button, direction: direction, address: "/button/\(index)"))
            }
        }
        return controls
    }

    // MARK: Network

    func setTransport(_ next: OSCTransport) {
        guard next != transport else { return }
        transport = next
        Defaults.set(next.rawValue, "osc.transport")
        applyNetwork(save: false)
    }

    /// Reopens the connection with the current settings. `save` is off at launch,
    /// so starting the app never rewrites what the user last applied.
    func applyNetwork(save: Bool = true) {
        listenPort = min(65_535, max(1, listenPort))
        targetPort = min(65_535, max(1, targetPort))
        targetHost = targetHost.trimmingCharacters(in: .whitespaces)
        if save {
            Defaults.set(listenPort, "osc.listenPort")
            Defaults.set(targetHost, "osc.targetHost")
            Defaults.set(targetPort, "osc.targetPort")
        }
        localAddresses = UDPSocket.localAddresses()
        statusText = ""
        tcpClients = 0

        if let framing = transport.framing {
            socket.close()
            listening = false
            tcpOut = targetHost.isEmpty ? .off : .connecting
            inbox.setFraming(framing)
            link.listen(port: UInt16(listenPort))
            link.connect(host: targetHost, port: UInt16(targetPort))
        } else {
            link.close()
            tcpOut = .off
            if let failure = socket.open(port: UInt16(listenPort)) {
                listening = false
                statusText = "Port \(listenPort): \(failure)"
                log.log(.osc, .input, source: "UDP \(listenPort)", "Cannot listen: \(failure)")
            } else {
                listening = true
                log.log(.osc, .input, source: "UDP \(listenPort)", "Listening")
            }
        }
    }

    private func linkEvent(_ event: TCPLink.Event) {
        guard transport != .udp else { return }
        let target = "\(targetHost):\(targetPort)"
        switch event {
        case let .listening(port):
            listening = true
            statusText = ""
            log.log(.osc, .input, source: "TCP \(port)", "Listening, \(transport.label)")
        case let .listenFailed(text):
            listening = false
            statusText = "Port \(listenPort): \(text)"
            log.log(.osc, .input, source: "TCP \(listenPort)", "Cannot listen: \(text)")
        case let .clientConnected(peer):
            tcpClients += 1
            log.log(.osc, .input, source: peer, "Connected to port \(listenPort)")
        case let .clientClosed(peer):
            tcpClients = max(0, tcpClients - 1)
            log.log(.osc, .input, source: peer, "Disconnected")
        case let .out(state):
            guard state != tcpOut else { return }
            // While it keeps failing for the same reason, one line is enough.
            let retrying = { if case .failed = self.tcpOut { return true } else { return false } }()
            switch state {
            case .connected: log.log(.osc, .output, source: target, "Connected, \(transport.label)")
            case let .failed(text): log.log(.osc, .output, source: target, "Not connected: \(text). Trying again every 2 seconds.")
            case .connecting, .off: break
            }
            if state == .connecting, retrying { return }
            tcpOut = state
        case let .sendFailed(text):
            log.log(.osc, .output, source: targetHost.isEmpty ? "TCP clients" : target, "Not sent: \(text)")
        }
    }

    /// Where outgoing messages go, for the log.
    private var destination: String {
        if transport != .udp, targetHost.isEmpty { return "TCP clients" }
        return "\(targetHost):\(targetPort)"
    }

    private func send(_ message: OSCMessage) {
        guard message.address.hasPrefix("/") else { return }
        let packet = OSCCodec.encode(message)
        if let framing = transport.framing {
            link.send(framing.encode(packet))
        } else {
            socket.send(packet, host: targetHost, port: UInt16(targetPort))
        }
        log.log(.osc, .output, source: destination, message.text)
        activity.mark(.osc, output: true)
    }

    // MARK: Controls

    func controls(_ kind: OSCControl.Kind, _ direction: OSCControl.Direction) -> [OSCControl] {
        controls.filter { $0.kind == kind && $0.direction == direction }
    }

    func value(_ id: UUID) -> Double {
        values[id] ?? 0
    }

    func isLit(_ control: OSCControl) -> Bool {
        value(control.id) >= 0.5
    }

    func update(_ id: UUID, _ change: (inout OSCControl) -> Void) {
        guard let index = controls.firstIndex(where: { $0.id == id }) else { return }
        change(&controls[index])
        save()
    }

    func add(_ kind: OSCControl.Kind, _ direction: OSCControl.Direction) {
        let number = controls(kind, direction).count + 1
        controls.append(OSCControl(kind: kind, direction: direction, address: "/\(kind.rawValue)/\(number)"))
        save()
    }

    func remove(_ id: UUID) {
        controls.removeAll { $0.id == id }
        values[id] = nil
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(controls) { Defaults.set(data, "osc.controls") }
    }

    /// Puts every fader and button of one direction back to its rest position.
    /// For outputs nothing is sent: this only clears the display.
    func reset(_ direction: OSCControl.Direction) {
        var next = values
        for control in controls where control.direction == direction {
            next[control.id] = nil
            pulses[control.id] = nil
        }
        guard next != values else { return }
        values = next
        log.log(.osc, source: direction == .output ? "OSC OUT" : "OSC IN",
                direction == .output ? "Faders and buttons reset, nothing sent" : "Faders and buttons reset")
    }

    /// An output fader moved.
    func setFader(_ id: UUID, _ normalised: Double) {
        guard let control = controls.first(where: { $0.id == id }), control.direction == .output else { return }
        let position = min(1, max(0, normalised))
        guard values[id] != position else { return }
        values[id] = position
        send(OSCMessage(address: control.address, arguments: [control.argument(position)]))
    }

    func press(_ id: UUID) {
        guard let control = controls.first(where: { $0.id == id }), control.direction == .output else { return }
        let position: Double = control.buttonMode == .toggle ? (value(id) >= 0.5 ? 0 : 1) : 1
        values[id] = position
        send(OSCMessage(address: control.address, arguments: [control.argument(position)]))
    }

    func release(_ id: UUID) {
        guard let control = controls.first(where: { $0.id == id }), control.direction == .output,
              control.buttonMode == .momentary else { return }
        values[id] = 0
        send(OSCMessage(address: control.address, arguments: [control.argument(0)]))
    }

    // MARK: Display timer

    func tick() {
        let now = HostTime.now()
        let batch = inbox.drain()
        var next = values

        // A button hit by a message without a value lights up briefly.
        for (id, start) in pulses where HostTime.elapsed(from: start, to: now) > 0.15 {
            pulses[id] = nil
            next[id] = 0
        }

        for message in batch {
            if let id = learning, let index = controls.firstIndex(where: { $0.id == id }) {
                controls[index].address = message.address
                learning = nil
                save()
            }
            for control in controls where control.direction == .input && control.address == message.address {
                if let number = message.firstNumber {
                    next[control.id] = control.normalised(number)
                    pulses[control.id] = nil
                } else if control.kind == .button {
                    next[control.id] = 1
                    pulses[control.id] = now
                }
            }
        }
        if next != values { values = next }
    }
}
