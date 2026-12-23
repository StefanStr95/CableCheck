import Foundation
import Network

/// A TCP listener plus one outgoing connection. It hands on the bytes as they arrive;
/// where one message ends and the next begins is for the user of the link to decide.
final class TCPLink {
    enum OutState: Equatable {
        case off
        case connecting
        case connected
        case failed(String)
    }

    enum Event {
        case listening(UInt16)
        case listenFailed(String)
        case clientConnected(String)
        case clientClosed(String)
        case out(OutState)
        case sendFailed(String)
    }

    /// Data and the peer as "address:port". Called on the link's queue.
    var onReceive: ((Data, String) -> Void)?
    /// Called on the link's queue.
    var onEvent: ((Event) -> Void)?

    private let queue: DispatchQueue
    private var listener: NWListener?
    private var clients: [String: NWConnection] = [:]
    private var out: NWConnection?
    private var outTarget: (host: String, port: UInt16)?
    private var outReady = false
    /// Counts the outgoing connections, so a late callback of an old one is ignored.
    private var outGeneration = 0
    private var listenGeneration = 0
    /// Failed attempts in a row. The first retry comes quickly: on a restart the other side
    /// is often just not listening yet.
    private var outFailures = 0

    init(label: String) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    private static func parameters() -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        if let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        if let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        return parameters
    }

    private static func name(_ endpoint: NWEndpoint) -> String {
        guard case let .hostPort(host, port) = endpoint else { return "\(endpoint)" }
        var text = "\(host)"
        if let percent = text.firstIndex(of: "%") { text = String(text[..<percent]) }
        return "\(text):\(port.rawValue)"
    }

    private static func text(_ error: NWError) -> String {
        switch error {
        case let .posix(code): return String(cString: strerror(code.rawValue))
        case let .dns(code): return "Name not found (\(code))"
        default: return "\(error)"
        }
    }

    // MARK: Listening

    /// Starts listening on `port`, or stops when it is nil. Connected clients are dropped.
    func listen(port: UInt16?) {
        queue.async { [self] in
            listenGeneration += 1
            listener?.cancel()
            listener = nil
            for connection in clients.values { connection.cancel() }
            clients.removeAll()
            guard let port else { return }
            startListener(port: port, generation: listenGeneration, attempt: 0)
        }
    }

    /// A listener that was just closed keeps its port for a moment. So "address in use" is
    /// tried again a few times before it is reported, which covers a restart on the same port.
    private func startListener(port: UInt16, generation: Int, attempt: Int) {
        guard generation == listenGeneration, let endpointPort = NWEndpoint.Port(rawValue: port) else { return }
        let failed: (NWError) -> Void = { [weak self] error in
            guard let self, generation == self.listenGeneration else { return }
            self.listener?.cancel()
            self.listener = nil
            if case .posix(.EADDRINUSE) = error, attempt < 8 {
                self.queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.startListener(port: port, generation: generation, attempt: attempt + 1)
                }
            } else {
                self.onEvent?(.listenFailed(TCPLink.text(error)))
            }
        }
        do {
            let listener = try NWListener(using: TCPLink.parameters(), on: endpointPort)
            listener.stateUpdateHandler = { [weak self] state in
                guard let self, generation == self.listenGeneration else { return }
                switch state {
                case .ready: self.onEvent?(.listening(port))
                case let .failed(error): failed(error)
                case let .waiting(error):
                    // A port that is taken is tried again. Anything else, a missing network for one,
                    // the listener gets over by itself, so it is reported and left running.
                    if case .posix(.EADDRINUSE) = error {
                        failed(error)
                    } else {
                        self.onEvent?(.listenFailed(TCPLink.text(error)))
                    }
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self, generation == self.listenGeneration else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch let error as NWError {
            failed(error)
        } catch {
            onEvent?(.listenFailed(error.localizedDescription))
        }
    }

    private func accept(_ connection: NWConnection) {
        let peer = TCPLink.name(connection.endpoint)
        clients[peer]?.cancel()
        clients[peer] = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed, .cancelled: self.dropClient(connection, peer)
            default: break
            }
        }
        connection.start(queue: queue)
        onEvent?(.clientConnected(peer))
        receive(on: connection, peer: peer) { [weak self] in self?.dropClient(connection, peer) }
    }

    private func dropClient(_ connection: NWConnection, _ peer: String) {
        guard clients[peer] === connection else { return }
        clients[peer] = nil
        connection.cancel()
        onEvent?(.clientClosed(peer))
    }

    // MARK: Outgoing connection

    /// Connects to `host`, and keeps trying until it works. An empty host closes the connection.
    func connect(host: String, port: UInt16) {
        queue.async { [self] in
            outTarget = host.isEmpty ? nil : (host, port)
            outFailures = 0
            outGeneration += 1
            let generation = outGeneration
            out?.cancel()
            out = nil
            outReady = false
            guard outTarget != nil else {
                onEvent?(.out(.off))
                return
            }
            onEvent?(.out(.connecting))
            // A short wait, so a listener that is closing at the other end (this app itself,
            // when it sends to its own port) is gone before the connection is made.
            queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, generation == self.outGeneration else { return }
                self.openOut()
            }
        }
    }

    private func openOut() {
        outGeneration += 1
        let generation = outGeneration
        out?.cancel()
        out = nil
        outReady = false
        guard let target = outTarget, let port = NWEndpoint.Port(rawValue: target.port) else {
            onEvent?(.out(.off))
            return
        }
        onEvent?(.out(.connecting))
        let connection = NWConnection(host: NWEndpoint.Host(target.host), port: port, using: TCPLink.parameters())
        let peer = "\(target.host):\(target.port)"
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, generation == self.outGeneration else { return }
            switch state {
            case .ready:
                self.outReady = true
                self.outFailures = 0
                self.onEvent?(.out(.connected))
                self.receive(on: connection, peer: peer) { [weak self] in
                    self?.outFailed("Closed by the other side", generation, lost: true)
                }
            case let .waiting(error):
                self.outFailed(TCPLink.text(error), generation)
            case let .failed(error):
                self.outFailed(TCPLink.text(error), generation)
            default:
                break
            }
        }
        connection.start(queue: queue)
        out = connection
    }

    /// `lost` marks a connection that was up and went away, which is always reported.
    private func outFailed(_ text: String, _ generation: Int, lost: Bool = false) {
        guard generation == outGeneration else { return }
        outReady = false
        out?.cancel()
        out = nil
        outFailures += 1
        // The quick first retry stays quiet, so a restart does not show an error that is gone at once.
        if lost || outFailures > 1 { onEvent?(.out(.failed(text))) }
        queue.asyncAfter(deadline: .now() + (outFailures == 1 ? 0.6 : 2)) { [weak self] in
            guard let self, generation == self.outGeneration, self.outTarget != nil else { return }
            self.openOut()
        }
    }

    // MARK: Data

    private func receive(on connection: NWConnection, peer: String, closed: @escaping () -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.onReceive?(data, peer) }
            if complete || error != nil {
                closed()
            } else {
                self.receive(on: connection, peer: peer, closed: closed)
            }
        }
    }

    /// Sends on the outgoing connection when a target is set, otherwise to every client
    /// that is connected to the listening port.
    func send(_ data: Data) {
        queue.async { [self] in
            if outTarget != nil {
                guard let out, outReady else {
                    onEvent?(.sendFailed("Not connected"))
                    return
                }
                out.send(content: data, completion: .contentProcessed { [weak self] error in
                    if let error { self?.onEvent?(.sendFailed(TCPLink.text(error))) }
                })
            } else if clients.isEmpty {
                onEvent?(.sendFailed("No client is connected"))
            } else {
                for connection in clients.values {
                    connection.send(content: data, completion: .contentProcessed { _ in })
                }
            }
        }
    }

    func close() {
        listen(port: nil)
        connect(host: "", port: 0)
    }
}
