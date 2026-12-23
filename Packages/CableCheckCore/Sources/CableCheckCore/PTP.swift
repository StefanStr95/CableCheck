import Foundation

/// Precision Time Protocol, the network clock of Dante (version 1), AES67 and ST 2110
/// (version 2 over UDP) and Milan/AVB (gPTP: version 2 straight on Ethernet).
/// Only reading: a tester that answered would take part in the election of the master.
public enum PTP {
    /// Sync and the delay requests.
    public static let eventPort: UInt16 = 319
    /// Announce, Follow_Up and the delay responses.
    public static let generalPort: UInt16 = 320
    /// 224.0.1.129 is the default domain of both versions, .130 to .132 are the alternate
    /// domains of version 1, and 224.0.0.107 carries the peer delay messages of version 2.
    public static let multicastGroups = ["224.0.1.129", "224.0.1.130", "224.0.1.131", "224.0.1.132", "224.0.0.107"]
    public static let etherType: UInt16 = 0x88F7

    public enum MessageType: Equatable, Sendable {
        case sync, delayRequest, peerDelayRequest, peerDelayResponse
        case followUp, delayResponse, peerDelayFollowUp, announce, signaling, management
        case other(UInt8)

        /// The message type number of version 2.
        public var code: UInt8 {
            switch self {
            case .sync: return 0x0
            case .delayRequest: return 0x1
            case .peerDelayRequest: return 0x2
            case .peerDelayResponse: return 0x3
            case .followUp: return 0x8
            case .delayResponse: return 0x9
            case .peerDelayFollowUp: return 0xA
            case .announce: return 0xB
            case .signaling: return 0xC
            case .management: return 0xD
            case let .other(code): return code
            }
        }

        public var label: String {
            switch self {
            case .sync: return "Sync"
            case .delayRequest: return "Delay_Req"
            case .peerDelayRequest: return "Pdelay_Req"
            case .peerDelayResponse: return "Pdelay_Resp"
            case .followUp: return "Follow_Up"
            case .delayResponse: return "Delay_Resp"
            case .peerDelayFollowUp: return "Pdelay_Resp_Follow_Up"
            case .announce: return "Announce"
            case .signaling: return "Signaling"
            case .management: return "Management"
            case let .other(code): return String(format: "Type %X", code)
            }
        }

        fileprivate init(code: UInt8) {
            switch code {
            case 0x0: self = .sync
            case 0x1: self = .delayRequest
            case 0x2: self = .peerDelayRequest
            case 0x3: self = .peerDelayResponse
            case 0x8: self = .followUp
            case 0x9: self = .delayResponse
            case 0xA: self = .peerDelayFollowUp
            case 0xB: self = .announce
            case 0xC: self = .signaling
            case 0xD: self = .management
            default: self = .other(code)
            }
        }
    }

    public struct Timestamp: Equatable, Sendable {
        public var seconds: UInt64
        public var nanoseconds: UInt32

        public init(seconds: UInt64, nanoseconds: UInt32) {
            self.seconds = seconds
            self.nanoseconds = nanoseconds
        }
    }

    /// What a master tells about the clock at the top, the grandmaster.
    /// Version 2 says it in Announce, version 1 in every Sync.
    public struct Grandmaster: Equatable, Sendable {
        public var identity: String
        // Version 2.
        public var priority1: Int?
        public var priority2: Int?
        public var clockClass: Int?
        public var accuracy: UInt8?
        public var timeSource: UInt8?
        // Version 1.
        public var stratum: Int?
        public var identifier: String?
        public var preferred: Bool?

        public var stepsRemoved: Int
        public var utcOffset: Int

        /// True when another clock is named, or the same one describes itself differently.
        public func differs(from other: Grandmaster) -> Bool {
            var a = self, b = other
            // The offset to UTC is not a quality of the clock.
            a.utcOffset = 0
            b.utcOffset = 0
            return a != b
        }
    }

    public struct Message: Equatable, Sendable {
        public var version: Int
        /// The 802.1AS profile, as Milan and AVB use it.
        public var gPTP = false
        public var type: MessageType
        /// Domain number of version 2, or the subdomain name of version 1 such as "_DFLT".
        public var domain: String
        /// Identity of the sending clock: its MAC address, in version 2 with FF-FE in the middle.
        public var clock: String
        public var port: Int
        public var sequence: UInt16
        /// The exact send time follows in a Follow_Up.
        public var twoStep = false
        public var unicast = false
        /// Base 2 logarithm of the seconds between two messages of this kind.
        public var logInterval: Int?
        public var timestamp: Timestamp?
        public var grandmaster: Grandmaster?
        /// Flags of an Announce. The time counts from 1970 in TAI when `ptpTimescale` is set.
        public var ptpTimescale = false
        public var utcOffsetValid = false
        public var timeTraceable = false
        public var frequencyTraceable = false
        public var leap61 = false
        public var leap59 = false
    }

    // MARK: Reading

    public static func parse(_ data: Data) -> Message? {
        let bytes = [UInt8](data)
        guard bytes.count >= 34 else { return nil }
        // Version 1 starts with its version as two bytes, version 2 has it in the second byte.
        if bytes[0] == 0, bytes[1] == 1 { return parseVersion1(bytes) }
        if bytes[1] & 0x0F == 2 { return parseVersion2(bytes) }
        return nil
    }

    private static func word(_ bytes: [UInt8], _ offset: Int) -> Int {
        Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
    }

    private static func long(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16 | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
    }

    private static func signed(_ value: Int) -> Int { Int(Int16(truncatingIfNeeded: value)) }

    public static func identity(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: "-")
    }

    private static func ascii(_ bytes: ArraySlice<UInt8>) -> String {
        String(decoding: bytes.prefix { $0 != 0 }.filter { $0 >= 0x20 && $0 < 0x7F }, as: UTF8.self)
            .trimmingCharacters(in: .whitespaces)
    }

    private static func parseVersion2(_ bytes: [UInt8]) -> Message? {
        let length = word(bytes, 2)
        // Ethernet pads short frames, so more bytes than the message says are fine.
        guard length >= 34, length <= bytes.count else { return nil }
        var message = Message(version: 2, type: MessageType(code: bytes[0] & 0x0F), domain: "\(bytes[4])",
                              clock: identity(bytes[20..<28]), port: word(bytes, 28), sequence: UInt16(word(bytes, 30)))
        message.gPTP = bytes[0] >> 4 == 1
        message.twoStep = bytes[6] & 0x02 != 0
        message.unicast = bytes[6] & 0x04 != 0
        if bytes[33] != 0x7F { message.logInterval = Int(Int8(bitPattern: bytes[33])) }

        switch message.type {
        case .sync, .followUp, .delayRequest, .delayResponse:
            guard length >= 44 else { break }
            let seconds = UInt64(word(bytes, 34)) << 32 | UInt64(long(bytes, 36))
            message.timestamp = Timestamp(seconds: seconds, nanoseconds: long(bytes, 40))
        case .announce:
            guard length >= 64 else { break }
            message.leap61 = bytes[7] & 0x01 != 0
            message.leap59 = bytes[7] & 0x02 != 0
            message.utcOffsetValid = bytes[7] & 0x04 != 0
            message.ptpTimescale = bytes[7] & 0x08 != 0
            message.timeTraceable = bytes[7] & 0x10 != 0
            message.frequencyTraceable = bytes[7] & 0x20 != 0
            message.grandmaster = Grandmaster(identity: identity(bytes[53..<61]),
                                              priority1: Int(bytes[47]), priority2: Int(bytes[52]),
                                              clockClass: Int(bytes[48]), accuracy: bytes[49], timeSource: bytes[63],
                                              stepsRemoved: word(bytes, 61), utcOffset: signed(word(bytes, 44)))
        default:
            break
        }
        return message
    }

    private static func parseVersion1(_ bytes: [UInt8]) -> Message? {
        guard bytes.count >= 40 else { return nil }
        let type: MessageType
        switch bytes[32] {
        case 0: type = .sync
        case 1: type = .delayRequest
        case 2: type = .followUp
        case 3: type = .delayResponse
        case 4: type = .management
        default: type = .other(bytes[32])
        }
        var message = Message(version: 1, type: type, domain: ascii(bytes[4..<20]),
                              clock: identity(bytes[22..<28]), port: word(bytes, 28), sequence: UInt16(word(bytes, 30)))
        let flags = word(bytes, 34)
        message.leap61 = flags & 0x01 != 0
        message.leap59 = flags & 0x02 != 0
        // "Assist": the exact time follows in a Follow_Up.
        message.twoStep = flags & 0x08 != 0

        switch type {
        case .sync, .delayRequest:
            guard bytes.count >= 124 else { break }
            message.timestamp = Timestamp(seconds: UInt64(long(bytes, 40)), nanoseconds: long(bytes, 44) & 0x7FFF_FFFF)
            guard type == .sync else { break }
            message.logInterval = Int(Int8(bitPattern: bytes[83]))
            message.grandmaster = Grandmaster(identity: identity(bytes[54..<60]),
                                              stratum: Int(bytes[67]), identifier: ascii(bytes[68..<72]),
                                              preferred: bytes[77] != 0,
                                              stepsRemoved: word(bytes, 90), utcOffset: signed(word(bytes, 50)))
        case .followUp:
            guard bytes.count >= 52 else { break }
            message.timestamp = Timestamp(seconds: UInt64(long(bytes, 44)), nanoseconds: long(bytes, 48) & 0x7FFF_FFFF)
        default:
            break
        }
        return message
    }

    /// The PTP message inside an Ethernet frame, with the address it came from.
    /// Nil when the frame carries something else.
    public static func payload(ofEthernetFrame frame: Data) -> (message: Data, source: String)? {
        let bytes = [UInt8](frame)
        guard bytes.count >= 14 + 34 else { return nil }
        var offset = 12
        // One VLAN tag may sit before the type.
        if word(bytes, offset) == 0x8100, bytes.count >= 18 + 34 { offset += 4 }
        guard word(bytes, offset) == Int(etherType) else { return nil }
        let source = bytes[6..<12].map { String(format: "%02X", $0) }.joined(separator: ":")
        return (Data(bytes[(offset + 2)...]), source)
    }

    // MARK: Reading from Ethernet

    /// A PTP message found in a captured Ethernet frame.
    public struct Captured: Equatable, Sendable {
        public var message: Data
        /// Who sent it: the Ethernet address for PTP straight on Ethernet, the IP address for PTP over UDP.
        public var source: String
        /// Straight on Ethernet, without IP.
        public var layer2: Bool
        /// The number of the VLAN the frame was tagged with, nil without a tag. Networks that share
        /// one port as VLANs are separate networks, each with its own master.
        public var vlan: Int?
    }

    /// The PTP message in a captured Ethernet frame: either straight on Ethernet, or in a UDP
    /// packet over IPv4 to one of `ports`. Reading PTP this way leaves the ports themselves
    /// to the programs on this Mac that take part in the clock. One VLAN tag is looked through.
    public static func captured(fromEthernetFrame frame: Data, ports: [UInt16]) -> Captured? {
        let bytes = [UInt8](frame)
        guard bytes.count >= 14 else { return nil }
        var offset = 12
        var vlan: Int?
        if word(bytes, offset) == 0x8100 {
            guard bytes.count >= 18 else { return nil }
            // Number 0 is no VLAN: such a tag only carries a priority.
            let number = word(bytes, 14) & 0x0FFF
            if number != 0 { vlan = number }
            offset += 4
        }
        let type = word(bytes, offset)
        let start = offset + 2
        if type == Int(etherType) {
            guard bytes.count >= start + 34 else { return nil }
            let source = bytes[6..<12].map { String(format: "%02X", $0) }.joined(separator: ":")
            return Captured(message: Data(bytes[start...]), source: source, layer2: true, vlan: vlan)
        }
        // IPv4 with UDP in it, in one piece.
        guard type == 0x0800, bytes.count >= start + 20, bytes[start] >> 4 == 4 else { return nil }
        let headerLength = Int(bytes[start] & 0x0F) * 4
        guard headerLength >= 20, bytes[start + 9] == 17, word(bytes, start + 6) & 0x3FFF == 0 else { return nil }
        let udp = start + headerLength
        guard bytes.count >= udp + 8, ports.contains(UInt16(word(bytes, udp + 2))) else { return nil }
        let length = word(bytes, udp + 4)
        guard length >= 8 + 34, udp + length <= bytes.count else { return nil }
        let source = bytes[(start + 12)..<(start + 16)].map { String($0) }.joined(separator: ".")
        return Captured(message: Data(bytes[(udp + 8)..<(udp + length)]), source: source, layer2: false, vlan: vlan)
    }

    /// One instruction of a Berkeley Packet Filter program, as the capture device of the system takes it.
    public struct FilterInstruction: Equatable, Sendable {
        public var code: UInt16
        public var jumpTrue: UInt8
        public var jumpFalse: UInt8
        public var value: UInt32
    }

    /// The filter program that lets through the frames `captured(fromEthernetFrame:ports:)` reads,
    /// so the system hands over PTP only and not all traffic of the interface.
    public static func captureFilter(ports: [UInt16]) -> [FilterInstruction] {
        enum Target: Equatable { case next, accept, reject, tagged }
        struct Step {
            var code: UInt16
            var value: UInt32
            var yes = Target.next
            var no = Target.next
        }
        let loadHalf: UInt16 = 0x28, loadByte: UInt16 = 0x30, loadHeaderLength: UInt16 = 0xB1, loadHalfAfterHeader: UInt16 = 0x48
        let jumpEqual: UInt16 = 0x15, jumpAnyBit: UInt16 = 0x45, finish: UInt16 = 0x06

        /// The checks for a frame whose IP header would start at `base`.
        func section(base: UInt32, otherwise: Target) -> [Step] {
            var steps = [Step(code: loadHalf, value: base - 2)]
            guard !ports.isEmpty else {
                return steps + [Step(code: jumpEqual, value: UInt32(etherType), yes: .accept, no: otherwise)]
            }
            steps += [
                Step(code: jumpEqual, value: UInt32(etherType), yes: .accept),
                Step(code: jumpEqual, value: 0x0800, no: otherwise),
                Step(code: loadByte, value: base + 9),
                Step(code: jumpEqual, value: 17, no: .reject),
                // Not a piece of a split packet.
                Step(code: loadHalf, value: base + 6),
                Step(code: jumpAnyBit, value: 0x3FFF, yes: .reject),
                Step(code: loadHeaderLength, value: base),
                Step(code: loadHalfAfterHeader, value: base + 2),
            ]
            for (index, port) in ports.enumerated() {
                steps.append(Step(code: jumpEqual, value: UInt32(port), yes: .accept, no: index == ports.count - 1 ? .reject : .next))
            }
            return steps
        }

        let plain = section(base: 14, otherwise: .tagged)
        // Behind one VLAN tag everything sits four bytes later.
        let tag = [Step(code: jumpEqual, value: 0x8100, no: .reject)]
        let steps = plain + tag + section(base: 18, otherwise: .reject)
        let accept = steps.count, reject = steps.count + 1

        var program: [FilterInstruction] = []
        for (index, step) in steps.enumerated() {
            func distance(_ target: Target) -> UInt8 {
                switch target {
                case .next: return 0
                case .accept: return UInt8(accept - index - 1)
                case .reject: return UInt8(reject - index - 1)
                case .tagged: return UInt8(plain.count - index - 1)
                }
            }
            let jumps = step.code == jumpEqual || step.code == jumpAnyBit
            program.append(FilterInstruction(code: step.code, jumpTrue: jumps ? distance(step.yes) : 0,
                                             jumpFalse: jumps ? distance(step.no) : 0, value: step.value))
        }
        program.append(FilterInstruction(code: finish, jumpTrue: 0, jumpFalse: 0, value: 65_535))
        program.append(FilterInstruction(code: finish, jumpTrue: 0, jumpFalse: 0, value: 0))
        return program
    }

    // MARK: Plain words

    /// "8 per second", "every 2 seconds".
    public static func intervalText(log: Int) -> String {
        if log < 0 { return "\(1 << min(-log, 12)) per second" }
        if log == 0 { return "1 per second" }
        return "every \(1 << min(log, 12)) seconds"
    }

    public static func clockClassText(_ value: Int) -> String {
        switch value {
        case 6: return "locked to a primary reference"
        case 7: return "holdover, was locked to a primary reference"
        case 13: return "locked to an application reference"
        case 14: return "holdover, was locked to an application reference"
        case 52, 58: return "degraded, lost its primary reference"
        case 187, 193: return "degraded, lost its reference"
        case 248: return "default, free running"
        case 255: return "slave only"
        default: return ""
        }
    }

    public static func accuracyText(_ code: UInt8) -> String {
        let steps = ["1 ps", "2.5 ps", "10 ps", "25 ps", "100 ps", "250 ps", "1 ns", "2.5 ns", "10 ns",
                     "25 ns", "100 ns", "250 ns", "1 µs", "2.5 µs", "10 µs", "25 µs", "100 µs", "250 µs",
                     "1 ms", "2.5 ms", "10 ms", "25 ms", "100 ms", "250 ms", "1 s", "10 s"]
        switch code {
        case 0x17...0x30: return "within " + steps[Int(code) - 0x17]
        case 0x31: return "worse than 10 s"
        case 0xFE: return "unknown"
        default: return String(format: "code %02X", code)
        }
    }

    public static func timeSourceText(_ code: UInt8) -> String {
        switch code {
        case 0x10: return "atomic clock"
        case 0x20: return "GPS"
        case 0x30: return "terrestrial radio"
        case 0x39: return "serial time code"
        case 0x40: return "PTP"
        case 0x50: return "NTP"
        case 0x60: return "hand set"
        case 0x90: return "other"
        case 0xA0: return "internal oscillator"
        default: return String(format: "code %02X", code)
        }
    }

    /// Stratum of version 1, the forerunner of the clock class.
    public static func stratumText(_ value: Int) -> String {
        switch value {
        case 0: return "forced to be master"
        case 1: return "primary reference"
        case 2: return "secondary reference"
        case 3: return "locked to an external source"
        case 4: return "default"
        case 255: return "never master"
        default: return ""
        }
    }

    /// One line about the grandmaster's quality, for the log.
    public static func qualityText(_ grandmaster: Grandmaster) -> String {
        var parts: [String] = []
        if let p1 = grandmaster.priority1, let p2 = grandmaster.priority2 { parts.append("priority \(p1)/\(p2)") }
        if let value = grandmaster.clockClass {
            let meaning = clockClassText(value)
            parts.append("class \(value)" + (meaning.isEmpty ? "" : " (\(meaning))"))
        }
        if let code = grandmaster.accuracy, code != 0xFE { parts.append("accuracy " + accuracyText(code)) }
        if let code = grandmaster.timeSource { parts.append(timeSourceText(code)) }
        if let value = grandmaster.stratum {
            let meaning = stratumText(value)
            parts.append("stratum \(value)" + (meaning.isEmpty ? "" : " (\(meaning))"))
        }
        if let identifier = grandmaster.identifier, !identifier.isEmpty { parts.append("identifier \(identifier)") }
        if grandmaster.preferred == true { parts.append("preferred master") }
        parts.append(grandmaster.stepsRemoved == 1 ? "1 step away" : "\(grandmaster.stepsRemoved) steps away")
        return parts.joined(separator: ", ")
    }

    /// The time a master sends. A clock that counts from 1970 gives a date; one that counts
    /// from its own start gives the time it has been running.
    /// `utcOffset` is taken off when the master says it is valid, which turns TAI into UTC.
    public static func timeText(_ time: Timestamp, utcOffset: Int?) -> String {
        guard time.seconds >= 1_000_000_000, time.seconds < 100_000_000_000 else {
            let total = time.seconds
            let clock = String(format: "%02d:%02d:%02d", total / 3600 % 24, total / 60 % 60, total % 60)
            return total >= 86_400 ? "\(total / 86_400) d \(clock) since its start" : "\(clock) since its start"
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        let date = Date(timeIntervalSince1970: Double(Int(time.seconds) - (utcOffset ?? 0)))
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d-%02d-%02d %02d:%02d:%02d %@", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0,
                      parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0, utcOffset == nil ? "TAI" : "UTC")
    }
}
