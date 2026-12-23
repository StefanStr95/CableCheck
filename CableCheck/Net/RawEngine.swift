import CableCheckCore
import SwiftUI

enum RawTransport: String, CaseIterable, Identifiable {
    case udp, tcp

    var id: String { rawValue }
    var label: String { rawValue.uppercased() }
}

/// One stored message of the NET tab.
struct RawMessage: Identifiable, Codable, Equatable {
    enum Mode: String, Codable, CaseIterable {
        case text, hex
        var label: String { rawValue.uppercased() }
    }

    enum Ending: String, Codable, CaseIterable {
        case none, cr, lf, crlf

        var label: String {
            switch self {
            case .none: return "NONE"
            case .cr: return "CR"
            case .lf: return "LF"
            case .crlf: return "CRLF"
            }
        }

        var bytes: [UInt8] {
            switch self {
            case .none: return []
            case .cr: return [0x0D]
            case .lf: return [0x0A]
            case .crlf: return [0x0D, 0x0A]
            }
        }
    }

    var id = UUID()
    var text: String
    var mode = Mode.text
    /// Added after the text. Not used for hex.
    var ending = Ending.none

    /// What goes on the wire, or nil when the hex cannot be read.
    var bytes: [UInt8]? {
        switch mode {
        case .text: return RawText.bytes(text: text) + ending.bytes
        case .hex: return RawText.bytes(hex: text)
        }
    }
}

struct RawReceived: Identifiable {
    let id: UInt64
    let time: String
    let peer: String
    let count: Int
    let text: String
    let hex: String
}

/// Receive side. Called on the socket queues.
final class RawInbox {
    private let lock = UnfairLock()
    private var pending: [RawReceived] = []
    private var nextID: UInt64 = 0
    private let log: LogStore
    private let activity: ActivityStore
    private let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    init(log: LogStore, activity: ActivityStore) {
        self.log = log
        self.activity = activity
    }

    /// "12 bytes  "PWR ON\r\n"  50 57 52 …", for the log.
    static func describe(_ bytes: [UInt8]) -> String {
        let text = RawText.printable(Array(bytes.prefix(80))) + (bytes.count > 80 ? "…" : "")
        let hex = MIDIText.hex(Array(bytes.prefix(24))) + (bytes.count > 24 ? " …" : "")
        return "\(bytes.count) byte\(bytes.count == 1 ? "" : "s")  \"\(text)\"  \(hex)"
    }

    func received(_ data: Data, from peer: String) {
        activity.mark(.net, output: false)
        let bytes = [UInt8](data)
        log.log(.net, .input, source: peer, RawInbox.describe(bytes))
        lock.withLock {
            let shown = Array(bytes.prefix(1024))
            pending.append(RawReceived(id: nextID, time: formatter.string(from: Date()), peer: peer, count: bytes.count,
                                       text: RawText.printable(shown) + (bytes.count > shown.count ? "…" : ""),
                                       hex: MIDIText.hex(shown) + (bytes.count > shown.count ? " …" : "")))
            nextID += 1
            if pending.count > 500 { pending.removeFirst(pending.count - 500) }
        }
    }

    func drain() -> [RawReceived] {
        lock.withLock {
            let batch = pending
            pending.removeAll(keepingCapacity: true)
            return batch
        }
    }
}

/// Plain bytes over UDP or TCP, for devices that are controlled with text or binary commands.
@MainActor
final class RawEngine: ObservableObject {
    static let receivedLimit = 300

    @Published private(set) var transport: RawTransport
    @Published var listenPort: Int
    @Published var targetHost: String
    @Published var targetPort: Int
    @Published private(set) var listening = false
    @Published private(set) var statusText = ""
    @Published private(set) var tcpOut = TCPLink.OutState.off
    @Published private(set) var tcpClients = 0
    @Published private(set) var localAddresses: [String] = []
    @Published private(set) var messages: [RawMessage]
    @Published private(set) var received: [RawReceived] = []

    private let log: LogStore
    private let activity: ActivityStore
    private let socket = UDPSocket(label: "cablecheck.net.udp")
    private let link = TCPLink(label: "cablecheck.net.tcp")
    private let inbox: RawInbox

    init(log: LogStore, activity: ActivityStore) {
        self.log = log
        self.activity = activity
        inbox = RawInbox(log: log, activity: activity)
        transport = RawTransport(rawValue: Defaults.string("net.transport") ?? "") ?? .udp
        listenPort = Defaults.int("net.listenPort", default: 9000)
        targetHost = Defaults.string("net.targetHost") ?? "127.0.0.1"
        targetPort = Defaults.int("net.targetPort", default: 9000)
        if let data = Defaults.store.data(forKey: "net.messages"),
           let saved = try? JSONDecoder().decode([RawMessage].self, from: data) {
            messages = saved
        } else {
            messages = [RawMessage(text: "Hello", ending: .crlf),
                        RawMessage(text: "02 50 4F 4E 03", mode: .hex)]
        }

        socket.onReceive = { [inbox] data, sender in inbox.received(data, from: sender) }
        socket.onError = { [log] text in log.log(.net, .output, source: "UDP", text) }
        link.onReceive = { [inbox] data, peer in inbox.received(data, from: peer) }
        link.onEvent = { [weak self] event in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.linkEvent(event) } }
        }
        applyNetwork(save: false)
    }

    // MARK: Network

    func setTransport(_ next: RawTransport) {
        guard next != transport else { return }
        transport = next
        Defaults.set(next.rawValue, "net.transport")
        applyNetwork(save: false)
    }

    /// Reopens the connection with the current settings. `save` is off at launch.
    func applyNetwork(save: Bool = true) {
        listenPort = min(65_535, max(1, listenPort))
        targetPort = min(65_535, max(1, targetPort))
        targetHost = targetHost.trimmingCharacters(in: .whitespaces)
        if save {
            Defaults.set(listenPort, "net.listenPort")
            Defaults.set(targetHost, "net.targetHost")
            Defaults.set(targetPort, "net.targetPort")
        }
        localAddresses = UDPSocket.localAddresses()
        statusText = ""
        tcpClients = 0

        switch transport {
        case .tcp:
            socket.close()
            listening = false
            tcpOut = targetHost.isEmpty ? .off : .connecting
            link.listen(port: UInt16(listenPort))
            link.connect(host: targetHost, port: UInt16(targetPort))
        case .udp:
            link.close()
            tcpOut = .off
            if let failure = socket.open(port: UInt16(listenPort)) {
                listening = false
                statusText = "Port \(listenPort): \(failure)"
                log.log(.net, .input, source: "UDP \(listenPort)", "Cannot listen: \(failure)")
            } else {
                listening = true
                log.log(.net, .input, source: "UDP \(listenPort)", "Listening")
            }
        }
    }

    private func linkEvent(_ event: TCPLink.Event) {
        guard transport == .tcp else { return }
        let target = "\(targetHost):\(targetPort)"
        switch event {
        case let .listening(port):
            listening = true
            statusText = ""
            log.log(.net, .input, source: "TCP \(port)", "Listening")
        case let .listenFailed(text):
            listening = false
            statusText = "Port \(listenPort): \(text)"
            log.log(.net, .input, source: "TCP \(listenPort)", "Cannot listen: \(text)")
        case let .clientConnected(peer):
            tcpClients += 1
            log.log(.net, .input, source: peer, "Connected to port \(listenPort)")
        case let .clientClosed(peer):
            tcpClients = max(0, tcpClients - 1)
            log.log(.net, .input, source: peer, "Disconnected")
        case let .out(state):
            guard state != tcpOut else { return }
            // While it keeps failing for the same reason, one line is enough.
            let retrying = { if case .failed = self.tcpOut { return true } else { return false } }()
            switch state {
            case .connected: log.log(.net, .output, source: target, "Connected")
            case let .failed(text): log.log(.net, .output, source: target, "Not connected: \(text). Trying again every 2 seconds.")
            case .connecting, .off: break
            }
            if state == .connecting, retrying { return }
            tcpOut = state
        case let .sendFailed(text):
            log.log(.net, .output, source: destination, "Not sent: \(text)")
        }
    }

    private var destination: String {
        if transport == .tcp, targetHost.isEmpty { return "TCP clients" }
        return "\(targetHost):\(targetPort)"
    }

    // MARK: Messages

    func send(_ id: UUID) {
        guard let message = messages.first(where: { $0.id == id }) else { return }
        guard let bytes = message.bytes else {
            log.log(.net, .output, source: destination, "Not sent: \"\(message.text)\" is not hex")
            return
        }
        guard !bytes.isEmpty else { return }
        switch transport {
        case .udp: socket.send(Data(bytes), host: targetHost, port: UInt16(targetPort))
        case .tcp: link.send(Data(bytes))
        }
        log.log(.net, .output, source: destination, RawInbox.describe(bytes))
        activity.mark(.net, output: true)
    }

    func update(_ id: UUID, _ change: (inout RawMessage) -> Void) {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
        change(&messages[index])
        save()
    }

    func add() {
        messages.append(RawMessage(text: ""))
        save()
    }

    func remove(_ id: UUID) {
        messages.removeAll { $0.id == id }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(messages) { Defaults.set(data, "net.messages") }
    }

    func clearReceived() {
        received = []
    }

    // MARK: Display timer

    func tick() {
        let batch = inbox.drain()
        guard !batch.isEmpty else { return }
        var next = received
        next.append(contentsOf: batch)
        if next.count > RawEngine.receivedLimit { next.removeFirst(next.count - RawEngine.receivedLimit) }
        received = next
    }
}
