import SwiftUI

struct LogView: View {
    @EnvironmentObject private var log: LogStore

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(log.visible) { entry in
                        LogRow(entry: entry)
                    }
                }
                .padding(.vertical, 4)
            }
            .defaultScrollAnchor(.bottom)
            .background(Theme.inset)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 6) {
            Text("LOG")
                .font(Theme.title(17))
                .tracking(Theme.isModern ? 1.6 : 0)
                .foregroundStyle(Theme.isModern ? Theme.dim : Theme.text)
                .offset(y: Theme.isModern ? 0 : 2)
                .padding(.trailing, 6)

            ForEach(LogChannel.allCases) { channel in
                Button(channel.rawValue) { log.toggle(channel) }
                    .buttonStyle(HWButtonStyle(lit: log.enabledChannels.contains(channel), color: channel.keyColor, compact: true))
                    .help(channel.help)
            }

            Rectangle().fill(Theme.edge).frame(width: 1, height: 16).padding(.horizontal, 4)
            Button("IN") { log.showInput.toggle() }
                .buttonStyle(HWButtonStyle(lit: log.showInput, color: Theme.filterLit, compact: true))
            Button("OUT") { log.showOutput.toggle() }
                .buttonStyle(HWButtonStyle(lit: log.showOutput, color: Theme.filterLit, compact: true))

            Rectangle().fill(Theme.edge).frame(width: 1, height: 16).padding(.horizontal, 4)
            Picker("", selection: $log.connection) {
                Text("All connections").tag("")
                ForEach(log.connections, id: \.self) { connection in
                    Text(connection).tag(connection)
                }
            }
            .labelsHidden()
            .frame(minWidth: 130, maxWidth: 220)

            TextField("Search", text: $log.search)
                .insetField()
                .frame(minWidth: 90, maxWidth: 170)

            Spacer(minLength: 8)
            Text("\(log.visible.count)")
                .font(Theme.mono(10))
                .foregroundStyle(Theme.dim)
            Button(log.paused ? "PAUSED" : "PAUSE") { log.paused.toggle() }
                .buttonStyle(HWButtonStyle(lit: log.paused, color: Theme.amber, compact: true))
            Button("CLEAR") { log.clear() }
                .buttonStyle(HWButtonStyle(compact: true))
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(Faceplate(color: Theme.panel))
        .overlay(alignment: .bottom) { Groove() }
    }
}

struct LogRow: View {
    let entry: LogEntry

    private var directionText: String {
        switch entry.direction {
        case .input: return "◀ IN"
        case .output: return "OUT ▶"
        case .info: return ""
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(entry.time)
                .foregroundStyle(Theme.dim)
                .frame(width: 88, alignment: .leading)
            Text(entry.channel.rawValue)
                .fontWeight(.bold)
                .foregroundStyle(entry.channel.color)
                .frame(width: 42, alignment: .leading)
            Text(directionText)
                .foregroundStyle(entry.direction == .output ? Theme.amber : Theme.green)
                .frame(width: 44, alignment: .leading)
            Text(entry.source)
                .foregroundStyle(Theme.dim)
                .lineLimit(1)
                .frame(width: 190, alignment: .leading)
            Text(entry.text)
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .font(Theme.mono(11))
        .padding(.horizontal, 12)
        .frame(height: 19)
    }
}
