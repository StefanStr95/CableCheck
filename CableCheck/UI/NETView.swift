import SwiftUI

struct NETView: View {
    var body: some View {
        VStack(spacing: 12) {
            NETConnectionBar()
            HStack(alignment: .top, spacing: 12) {
                NETSendPanel()
                NETReceivedPanel()
            }
        }
        .padding(12)
    }
}

struct NETConnectionBar: View {
    @EnvironmentObject private var net: RawEngine

    var body: some View {
        Panel("CONNECTION · RAW DATA") {
            HStack(spacing: 10) {
                KeyGroup {
                    ForEach(RawTransport.allCases) { transport in
                        Button(Theme.legend(transport.label)) { net.setTransport(transport) }
                            .buttonStyle(HWButtonStyle(lit: net.transport == transport, compact: true))
                    }
                }
                .padding(.trailing, 6)

                LED(on: net.listening, color: Theme.green)
                FieldLabel("LISTEN PORT")
                TextField("", value: $net.listenPort, format: .number.grouping(.never))
                    .onSubmit { net.applyNetwork() }
                    .insetField()
                    .frame(width: 64)

                if net.transport == .tcp {
                    LED(on: net.tcpOut == .connected, color: Theme.amber)
                        .padding(.leading, 12)
                }
                FieldLabel("SEND TO")
                    .padding(.leading, net.transport == .udp ? 12 : 0)
                TextField(net.transport == .udp ? "host" : "host, or empty for clients", text: $net.targetHost)
                    .onSubmit { net.applyNetwork() }
                    .insetField()
                    .frame(width: 170)
                Text(":")
                    .font(Theme.label(13))
                    .foregroundStyle(Theme.dim)
                TextField("", value: $net.targetPort, format: .number.grouping(.never))
                    .onSubmit { net.applyNetwork() }
                    .insetField()
                    .frame(width: 64)
                Button(Theme.legend("APPLY")) { net.applyNetwork() }
                    .buttonStyle(HWButtonStyle(compact: true))

                Spacer(minLength: 8)
                status
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        if !net.statusText.isEmpty {
            Text(net.statusText)
                .font(Theme.label(11))
                .foregroundStyle(Theme.red)
                .lineLimit(1)
        } else if net.transport == .tcp {
            Text(tcpText)
                .font(Theme.label(11))
                .foregroundStyle(tcpFailed ? Theme.red : Theme.dim)
                .lineLimit(1)
        } else {
            Text(Theme.legend("THIS MAC") + "  " + (net.localAddresses.isEmpty ? "no network" : net.localAddresses.joined(separator: "  ")))
                .font(Theme.mono(10))
                .foregroundStyle(Theme.dim)
                .lineLimit(1)
        }
    }

    private var tcpFailed: Bool {
        if case .failed = net.tcpOut { return true }
        return false
    }

    private var tcpText: String {
        let clients = net.tcpClients == 1 ? "1 CLIENT" : "\(net.tcpClients) CLIENTS"
        switch net.tcpOut {
        case .off: return Theme.legend("SENDING TO \(clients) ON THE LISTEN PORT")
        case .connecting: return Theme.legend("CONNECTING…   \(clients) IN")
        case .connected: return Theme.legend("CONNECTED   \(clients) IN")
        case let .failed(text): return Theme.legend("NOT CONNECTED") + ": " + Theme.caps(text)
        }
    }
}

struct NETSendPanel: View {
    @EnvironmentObject private var net: RawEngine

    var body: some View {
        Panel(title: "SEND", fillHeight: true, accessory: {
            Button(Theme.legend("+ MESSAGE")) { net.add() }
                .buttonStyle(HWButtonStyle(compact: true))
        }) {
            ScrollView(.vertical) {
                VStack(spacing: 6) {
                    ForEach(net.messages) { message in
                        NETMessageRow(message: message)
                    }
                    Text(verbatim: "Text takes the escapes \\r \\n \\t \\0 \\\\ and \\xNN. Hex takes bytes like 02 50 4F 4E 03.")
                        .font(Theme.label(10.5))
                        .foregroundStyle(Theme.dim)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 4)
                }
            }
        }
    }
}

struct NETMessageRow: View {
    @EnvironmentObject private var net: RawEngine
    let message: RawMessage

    var body: some View {
        let bytes = message.bytes
        HStack(spacing: 6) {
            Button(Theme.legend("SEND")) { net.send(message.id) }
                .buttonStyle(HWButtonStyle(color: Theme.amber, compact: true))
                .disabled(bytes == nil || bytes?.isEmpty == true)
            KeyGroup(spacing: 2) {
                ForEach(RawMessage.Mode.allCases, id: \.self) { mode in
                    Button(Theme.legend(mode.label)) { net.update(message.id) { $0.mode = mode } }
                        .buttonStyle(HWButtonStyle(lit: message.mode == mode, compact: true))
                }
            }
            TextField(message.mode == .hex ? "02 50 4F 4E 03" : "text", text: Binding(
                get: { message.text }, set: { text in net.update(message.id) { $0.text = text } }))
                .onSubmit { net.send(message.id) }
                .insetField(code: true)
                .overlay(alignment: .trailing) {
                    if bytes == nil {
                        Text(Theme.legend("NOT HEX"))
                            .font(Theme.label(9))
                            .foregroundStyle(Theme.red)
                            .padding(.trailing, 6)
                    }
                }
            if message.mode == .text {
                KeyGroup(spacing: 2) {
                    ForEach(RawMessage.Ending.allCases, id: \.self) { ending in
                        Button(Theme.legend(ending.label)) { net.update(message.id) { $0.ending = ending } }
                            .buttonStyle(HWButtonStyle(lit: message.ending == ending, compact: true))
                    }
                }
                .help("What is added after the text")
            }
            Text(bytes.map { "\($0.count) B" } ?? "")
                .font(Theme.mono(10))
                .foregroundStyle(Theme.dim)
                .frame(width: 34, alignment: .trailing)
            Button("✕") { net.remove(message.id) }
                .buttonStyle(HWButtonStyle(compact: true))
                .help("Remove this message")
        }
        .padding(6)
        .padding(.leading, Theme.isSonaCue ? 6 : 0)
        .recessed(spine: Theme.netIn)
    }
}

struct NETReceivedPanel: View {
    @EnvironmentObject private var net: RawEngine

    var body: some View {
        Panel(title: "RECEIVED", fillHeight: true, accessory: {
            Button(Theme.legend("CLEAR")) { net.clearReceived() }
                .buttonStyle(HWButtonStyle(compact: true))
        }) {
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 7) {
                    ForEach(net.received) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(item.time)   \(item.peer)   \(item.count) byte\(item.count == 1 ? "" : "s")")
                                .font(Theme.mono(9.5))
                                .foregroundStyle(Theme.dim)
                            Text(item.text)
                                .font(Theme.code(11, .semibold))
                                .foregroundStyle(Theme.netIn)
                            Text(item.hex)
                                .font(Theme.code(10))
                                .foregroundStyle(Theme.text.opacity(0.75))
                        }
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(8)
            }
            .defaultScrollAnchor(.bottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if net.received.isEmpty {
                    Text(Theme.legend("NOTHING RECEIVED"))
                        .font(Theme.label(13))
                        .foregroundStyle(Theme.dim)
                }
            }
            .displayWindow(radius: 3)
        }
    }
}
