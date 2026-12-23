import CableCheckCore
import SwiftUI

struct PTPView: View {
    var body: some View {
        VStack(spacing: 12) {
            PTPNetworkBar()
            HStack(alignment: .top, spacing: 12) {
                PTPDomainPanel()
                PTPClocksPanel()
                    .frame(width: 440)
            }
        }
        .padding(12)
    }
}

/// "8 /s", "every 2 s".
private func ptpRateText(_ rate: Double) -> String {
    guard rate > 0 else { return "—" }
    if rate >= 0.95 {
        let tenths = (rate * 10).rounded() / 10
        return tenths == tenths.rounded() ? "\(Int(tenths)) /s" : String(format: "%.1f /s", tenths)
    }
    let interval = 1 / rate
    if interval < 9.95, abs(interval - interval.rounded()) >= 0.05 { return String(format: "every %.1f s", interval) }
    return "every \(Int(interval.rounded())) s"
}

struct PTPNetworkBar: View {
    @EnvironmentObject private var ptp: PTPEngine

    var body: some View {
        Panel("NETWORK") {
            HStack(spacing: 10) {
                switch ptp.source {
                case .capture:
                    LED(on: !ptp.captured.isEmpty, color: Theme.green)
                    FieldLabel(ptp.captured.isEmpty
                        ? (ptp.unreadable.isEmpty ? "READING: NO LINK" : "READING: NOTHING")
                        : "READING  " + ptp.captured.joined(separator: " "))
                        .help("PTP is read beside the traffic of these interfaces. No port is taken, so a program on this Mac that follows the clock is not disturbed.")
                    FieldLabel("UDP \(String(ptp.eventPort)) · \(String(ptp.generalPort))  AND  ETHERNET (gPTP)")
                        .padding(.leading, 14)
                        .help("Versions 1 (Dante) and 2 (AES67, ST 2110) use the two UDP ports. gPTP, the clock of Milan and AVB, does not use IP.")
                case .sockets:
                    Button(Theme.legend("LISTEN")) { ptp.setListening(!ptp.listening) }
                        .buttonStyle(HWButtonStyle(lit: ptp.listening, compact: true))
                        .help("Takes UDP ports \(String(ptp.eventPort)) and \(String(ptp.generalPort)) to read the network clock. A PTP program on this Mac that wants the ports for itself, a virtual soundcard for one, does not get them while they are taken here: start it first, or leave this off. Off after every start.")
                        .padding(.trailing, 4)
                    LED(on: ptp.listening && ptp.eventError == nil, color: Theme.green)
                    FieldLabel("UDP PORT \(String(ptp.eventPort))")
                        .help("Sync and delay requests of PTP version 1 (Dante) and version 2 (AES67, ST 2110)")
                    LED(on: ptp.listening && ptp.generalError == nil, color: Theme.green)
                        .padding(.leading, 8)
                    FieldLabel("UDP PORT \(String(ptp.generalPort))")
                        .help("Announce and Follow_Up")
                    LED(on: false, color: Theme.green)
                        .padding(.leading, 14)
                    FieldLabel(ptp.captureDenied ? "ETHERNET (gPTP) OFF: NO CAPTURE PERMISSION" : "ETHERNET (gPTP) OFF")
                        .help("The clock of Milan and AVB (gPTP) does not use IP and has to be read straight from Ethernet. macOS allows that only to users with capture permission, which the installer of Wireshark sets up.")
                }

                Spacer(minLength: 8)
                if let error = ptp.eventError ?? ptp.generalError {
                    Text(Theme.legend("CANNOT LISTEN") + ": " + Theme.caps(error))
                        .font(Theme.label(11))
                        .foregroundStyle(Theme.red)
                        .lineLimit(1)
                        .help("Another program on this Mac holds the PTP port for itself, for example a virtual soundcard for audio networks.")
                } else if let failed = ptp.unreadable.keys.sorted().first, let reason = ptp.unreadable[failed] {
                    Text(Theme.caps(failed) + (Theme.isSonaCue ? " not read: " : " NOT READ: ") + Theme.caps(reason))
                        .font(Theme.label(11))
                        .foregroundStyle(Theme.red)
                        .lineLimit(1)
                        .help("PTP on \(failed) is not read, although it has a link. CableCheck tries again every half minute.")
                } else {
                    Text(Theme.legend("LISTENS ONLY"))
                        .font(Theme.label(10.5))
                        .foregroundStyle(Theme.dim)
                        .help("CableCheck never sends PTP: a clock that speaks takes part in the election of the master.")
                    Text(Theme.legend("THIS MAC") + "  " + (ptp.localAddresses.isEmpty ? "no network" : ptp.localAddresses.joined(separator: "  ")))
                        .font(Theme.mono(10))
                        .foregroundStyle(Theme.dim)
                        .lineLimit(1)
                        .padding(.leading, 8)
                }
            }
        }
    }
}

struct PTPDomainPanel: View {
    @EnvironmentObject private var ptp: PTPEngine

    var body: some View {
        Panel(title: "NETWORK CLOCK", fillHeight: true, accessory: {
            HStack(spacing: 4) {
                Button(Theme.legend("LOG PACKETS")) { ptp.logPackets.toggle() }
                    .buttonStyle(HWButtonStyle(lit: ptp.logPackets, compact: true))
                    .help("Writes every PTP message to the log. Changes of master and faults are logged in any case.")
                    .padding(.trailing, 6)
                Button(Theme.legend("CLEAR")) { ptp.clear() }
                    .buttonStyle(HWButtonStyle(compact: true))
                    .help("Forgets every clock seen so far")
            }
        }) {
            if ptp.domains.isEmpty {
                let off = ptp.source == .sockets && !ptp.listening
                VStack(spacing: 6) {
                    Text(Theme.legend(off ? "PTP IS OFF" : "NO PTP RECEIVED"))
                        .font(Theme.label(13))
                    Text(off
                        ? "\(Theme.legend("LISTEN")) takes UDP ports \(String(ptp.eventPort)) and \(String(ptp.generalPort)) and shows the network clock of Dante, AES67 and ST 2110. With capture permission, which the installer of Wireshark sets up, CableCheck reads the clock without taking the ports, and that of Milan too."
                        : "Listening for the network clock of Dante, AES67, ST 2110 and Milan. Every clock domain that is heard appears here.")
                        .font(Theme.label(10.5))
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(Theme.dim)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // The interface is only named on the keys when there is more than one.
                let severalInterfaces = Set(ptp.domains.map(\.key.interface)).count > 1
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(ptp.domains) { domain in
                            Button {
                                ptp.selected = domain.key
                            } label: {
                                HStack(spacing: 5) {
                                    LED(on: domain.state == .running || domain.state == .conflict,
                                        color: domain.state == .running ? Theme.ptp : Theme.red, size: 6)
                                    Text(severalInterfaces && !domain.key.interface.isEmpty
                                        ? "\(domain.key.short)  \(domain.key.interface)" : domain.key.short)
                                }
                            }
                            .buttonStyle(HWButtonStyle(lit: ptp.selected == domain.key, compact: true))
                            .help("\(domain.key.place), as used by \(domain.key.usedBy)")
                        }
                    }
                    .padding(.bottom, 2)
                }
                .scrollIndicators(.never)

                if let domain = ptp.domains.first(where: { $0.key == ptp.selected }) {
                    PTPStatusWindow(domain: domain)
                    HStack(spacing: 16) {
                        StatusLamp(label: "SYNC", on: domain.state == .running || domain.state == .conflict, color: Theme.ptp)
                        if domain.key.version == 2 {
                            StatusLamp(label: "ANNOUNCE", on: domain.master?.announcing ?? false, color: Theme.ptp)
                        }
                        if domain.twoStep {
                            StatusLamp(label: "FOLLOW-UP", on: domain.state != .lost && !domain.followUpMissing, color: Theme.ptp)
                        }
                        StatusLamp(label: "FAULT", on: domain.state != .running || domain.followUpMissing, color: Theme.red)
                        Spacer(minLength: 8)
                        Text(Theme.caps(domain.key.usedBy))
                            .font(Theme.label(10.5))
                            .foregroundStyle(Theme.dim)
                    }
                    PTPFacts(domain: domain)
                    Spacer(minLength: 0)
                }
            }
        }
    }
}

/// The answer to "who is master, and does its clock arrive".
struct PTPStatusWindow: View {
    @EnvironmentObject private var ptp: PTPEngine
    let domain: PTPDomainInfo

    var body: some View {
        let good = domain.state == .running
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(Theme.legend("GRANDMASTER"))
                    .font(Theme.label(10.5))
                    .foregroundStyle(Theme.dim)
                Text(domain.grandmaster?.identity ?? "— — —")
                    .font(Theme.mono(24, .semibold))
                    .foregroundStyle(Theme.value(Theme.ptp).opacity(good ? 1 : 0.4))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .textSelection(.enabled)
                Text(masterText)
                    .font(Theme.mono(10))
                    .foregroundStyle(Theme.dim)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 5) {
                Text(stateText)
                    .font(Theme.isModern ? Theme.mono(18, .heavy) : Theme.title(26))
                    .foregroundStyle(!good ? Theme.red : Theme.isSonaCue ? Theme.green : Theme.ptp)
                    .lineLimit(1)
                    .fixedSize()
                Text(Theme.caps(domain.key.place))
                    .font(Theme.label(10.5))
                    .foregroundStyle(Theme.dim)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .displayWindow(radius: 3)
        .help(stateHelp)
    }

    private var stateText: String {
        switch domain.state {
        case .running: return Theme.legend("SYNC OK")
        case .conflict: return Theme.legend("\(max(2, domain.masters)) MASTERS")
        case .lost: return Theme.legend("SYNC LOST")
        case .noMaster: return Theme.legend("NO MASTER")
        }
    }

    private var stateHelp: String {
        switch domain.state {
        case .running: return "One master sends Sync on this domain."
        case .conflict: return "More than one master sends Sync on this domain. The clocks cannot agree, audio will click or drop out."
        case .lost: return "The master's Sync stopped. The values are the last ones received."
        case .noMaster:
            let text = "Clocks on this domain ask for the time, but no master sends Sync."
            // Through the ports, a master on this Mac is only heard when it sends its messages back to the Mac.
            return ptp.source == .sockets ? text + " A master that runs on this Mac itself may not be heard here." : text
        }
    }

    private var masterText: String {
        guard let master = domain.master else { return Theme.legend("NO MASTER HEARD") }
        let name = master.clock + (master.port == 1 ? "" : "#\(master.port)")
        let own = ptp.isLocal(master.host) ? " (this Mac)" : ""
        if let grandmaster = domain.grandmaster, grandmaster.stepsRemoved > 0 || !name.hasPrefix(grandmaster.identity) {
            return Theme.legend("VIA") + " \(name)  " + Theme.legend("AT") + " \(master.host)\(own)"
        }
        return Theme.legend("AT") + " \(master.host)\(own)"
    }
}

/// What the master says about its grandmaster, and how its messages arrive.
struct PTPFacts: View {
    let domain: PTPDomainInfo

    var body: some View {
        let live = domain.state == .running || domain.state == .conflict
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 7) {
                ForEach(quality, id: \.0) { PTPFact(label: $0.0, value: $0.1, lit: live) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 7) {
                ForEach(delivery, id: \.0) { PTPFact(label: $0.0, value: $0.1, lit: live, fault: $0.2) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, 4)
    }

    private var quality: [(String, String)] {
        guard let grandmaster = domain.grandmaster else {
            return [("GRANDMASTER", domain.key.version == 2 ? "no Announce received" : "—")]
        }
        var rows: [(String, String)] = []
        if let p1 = grandmaster.priority1, let p2 = grandmaster.priority2 {
            rows.append(("PRIORITY 1 / 2", "\(p1) / \(p2)"))
        }
        if let value = grandmaster.clockClass {
            let meaning = PTP.clockClassText(value)
            rows.append(("CLOCK CLASS", meaning.isEmpty ? "\(value)" : "\(value)  \(meaning)"))
        }
        if let code = grandmaster.accuracy { rows.append(("ACCURACY", PTP.accuracyText(code))) }
        if let code = grandmaster.timeSource { rows.append(("TIME SOURCE", PTP.timeSourceText(code))) }
        if let value = grandmaster.stratum {
            let meaning = PTP.stratumText(value)
            rows.append(("STRATUM", meaning.isEmpty ? "\(value)" : "\(value)  \(meaning)"))
        }
        if let identifier = grandmaster.identifier { rows.append(("IDENTIFIER", identifier.isEmpty ? "—" : identifier)) }
        if let preferred = grandmaster.preferred { rows.append(("PREFERRED", preferred ? "yes" : "no")) }
        rows.append(("STEPS AWAY", "\(grandmaster.stepsRemoved)"))
        return rows
    }

    private var delivery: [(String, String, Bool)] {
        var rows: [(String, String, Bool)] = []
        var sync = ptpRateText(domain.master?.syncRate ?? 0)
        if let log = domain.syncLog, (-8...4).contains(log) { sync += "   set: \(PTP.intervalText(log: log))" }
        rows.append(("SYNC", sync, false))
        rows.append(("SYNC TYPE", domain.twoStep ? (domain.followUpMissing ? "two-step, Follow_Up missing" : "two-step") : "one-step",
                     domain.followUpMissing))
        if domain.key.version == 2 {
            var announce = ptpRateText(domain.master?.announceRate ?? 0)
            if let log = domain.announceLog, (-4...4).contains(log) { announce += "   set: \(PTP.intervalText(log: log))" }
            rows.append(("ANNOUNCE", announce, false))
        }
        rows.append(("ARRIVAL JITTER", domain.jitter.map { String(format: "± %.1f ms", $0) } ?? "—", false))
        let lost = domain.master?.lost ?? 0
        rows.append(("SYNC MISSING", lost == 0 ? "0 packets" : lost == 1 ? "1 packet" : "\(lost) packets", lost > 0))
        if let time = domain.time {
            let offset = domain.utcOffsetValid ? domain.grandmaster?.utcOffset : nil
            rows.append(("TIME", PTP.timeText(time, utcOffset: offset), false))
        }
        if domain.key.version == 2, domain.grandmaster != nil {
            var scale = domain.ptpTimescale ? "PTP" : "arbitrary"
            if domain.timeTraceable && domain.frequencyTraceable {
                scale += ", traceable"
            } else if domain.timeTraceable {
                scale += ", time traceable"
            } else if domain.frequencyTraceable {
                scale += ", frequency traceable"
            }
            rows.append(("TIMESCALE", scale, false))
        }
        return rows
    }
}

struct PTPFact: View {
    let label: String
    let value: String
    var lit = true
    var fault = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            FieldLabel(label)
                .frame(width: 104, alignment: .leading)
            Text(value)
                .font(Theme.mono(11))
                .foregroundStyle(fault ? Theme.red : lit ? Theme.text : Theme.dim)
                .lineLimit(1)
                .textSelection(.enabled)
        }
    }
}

/// Every clock heard on the selected domain.
struct PTPClocksPanel: View {
    @EnvironmentObject private var ptp: PTPEngine

    var body: some View {
        let domain = ptp.domains.first { $0.key == ptp.selected }
        Panel(title: "CLOCKS", fillHeight: true, accessory: {
            if let domain {
                FieldLabel("\(domain.clocks.count) ON \(Theme.caps(domain.key.place))")
            }
        }) {
            if let domain {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(domain.clocks) { clock in
                            PTPClockRow(clock: clock)
                        }
                    }
                }
            } else {
                Text(Theme.legend("NO CLOCKS"))
                    .font(Theme.label(13))
                    .foregroundStyle(Theme.dim)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

struct PTPClockRow: View {
    @EnvironmentObject private var ptp: PTPEngine
    let clock: PTPClockInfo

    var body: some View {
        HStack(spacing: 9) {
            LED(on: clock.active && clock.role == .master, color: Theme.ptp)
            Text(roleText)
                .font(Theme.label(10.5))
                .foregroundStyle(clock.role == .master ? Theme.text : Theme.dim)
                .frame(width: 46, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(clock.clock + (clock.port == 1 ? "" : "#\(clock.port)"))
                    .font(Theme.mono(11, clock.role == .master ? .semibold : .regular))
                    .foregroundStyle(clock.active ? Theme.text : Theme.dim)
                    .lineLimit(1)
                Text(clock.host + (ptp.isLocal(clock.host) ? " (this Mac)" : ""))
                    .font(Theme.mono(9.5))
                    .foregroundStyle(Theme.dim)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            Text(rateText)
                .font(Theme.mono(10))
                .foregroundStyle(Theme.dim)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .recessed(spine: clock.active && clock.role == .master ? Theme.ptp : Color.white.opacity(0.3))
        .help(help)
    }

    private var roleText: String {
        switch clock.role {
        case .master: return Theme.legend("MASTER")
        case .slave: return Theme.legend("SLAVE")
        case .quiet: return Theme.legend("QUIET")
        }
    }

    private var rateText: String {
        switch clock.role {
        case .master: return clock.syncRate > 0 ? Theme.legend("SYNC") + " " + ptpRateText(clock.syncRate) : Theme.legend("ANNOUNCES")
        case .slave: return Theme.legend("ASKS") + " " + ptpRateText(clock.requestRate)
        case .quiet: return ""
        }
    }

    private var help: String {
        switch clock.role {
        case .master: return "Sends Sync or Announce: this clock gives the time, or wants to."
        case .slave: return "Sends delay requests: this clock follows a master and measures the way to it."
        case .quiet: return "Was heard earlier and is silent now."
        }
    }
}
