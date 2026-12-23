import Foundation

/// Art-Net: DMX512 and timecode in UDP packets on port 6454.
public enum ArtNet {
    public static let port: UInt16 = 6454
    /// Highest 15-bit port address (net, sub-net and universe together).
    public static let maxUniverse = 32_767

    private static let header: [UInt8] = Array("Art-Net".utf8) + [0]
    private static let opDMX: UInt16 = 0x5000
    private static let opPoll: UInt16 = 0x2000
    private static let opPollReply: UInt16 = 0x2100
    private static let opTimecode: UInt16 = 0x9700

    public enum Packet: Equatable, Sendable {
        case dmx(universe: Int, sequence: UInt8, data: [UInt8])
        /// `rateCode` is 0 for 24, 1 for 25, 2 for 29.97 drop and 3 for 30 fps, as in MTC.
        case timecode(Timecode, rateCode: UInt8)
        case poll
        case pollReply(name: String)
        case other(opcode: UInt16)
    }

    private static func start(_ opcode: UInt16) -> [UInt8] {
        // Opcode low byte first, then protocol version 14 high byte first.
        header + [UInt8(opcode & 0xFF), UInt8(opcode >> 8), 0, 14]
    }

    /// ArtDmx. `universe` is the 15-bit port address; up to 512 channels are sent,
    /// padded to an even count as the protocol asks.
    public static func dmx(universe: Int, sequence: UInt8, data: [UInt8]) -> Data {
        var levels = Array(data.prefix(512))
        if levels.count < 2 { levels += [UInt8](repeating: 0, count: 2 - levels.count) }
        if levels.count % 2 == 1 { levels.append(0) }
        let address = min(maxUniverse, max(0, universe))
        var bytes = start(opDMX)
        bytes += [sequence, 0, UInt8(address & 0xFF), UInt8(address >> 8),
                  UInt8(levels.count >> 8), UInt8(levels.count & 0xFF)]
        bytes += levels
        return Data(bytes)
    }

    /// ArtTimeCode.
    public static func timecode(_ timecode: Timecode, rateCode: UInt8) -> Data {
        var bytes = start(opTimecode)
        bytes += [0, 0, UInt8(clamping: timecode.frames), UInt8(clamping: timecode.seconds),
                  UInt8(clamping: timecode.minutes), UInt8(clamping: timecode.hours), rateCode & 3]
        return Data(bytes)
    }

    public static func parse(_ data: Data) -> Packet? {
        let bytes = [UInt8](data)
        guard bytes.count >= 10, Array(bytes[0..<8]) == header else { return nil }
        let opcode = UInt16(bytes[8]) | UInt16(bytes[9]) << 8
        switch opcode {
        case opDMX:
            guard bytes.count >= 18 else { return nil }
            let length = min(512, Int(bytes[16]) << 8 | Int(bytes[17]))
            guard bytes.count >= 18 + length else { return nil }
            let universe = Int(bytes[14]) | Int(bytes[15] & 0x7F) << 8
            return .dmx(universe: universe, sequence: bytes[12], data: Array(bytes[18..<18 + length]))
        case opTimecode:
            guard bytes.count >= 19 else { return nil }
            let timecode = Timecode(hours: Int(bytes[17]), minutes: Int(bytes[16]),
                                    seconds: Int(bytes[15]), frames: Int(bytes[14]))
            return .timecode(timecode, rateCode: bytes[18] & 3)
        case opPoll:
            return .poll
        case opPollReply:
            guard bytes.count >= 44 else { return .pollReply(name: "") }
            return .pollReply(name: text(bytes[26..<44]))
        default:
            return .other(opcode: opcode)
        }
    }

    /// "net:sub-net:universe", the way consoles and nodes often show a port address.
    public static func addressText(_ universe: Int) -> String {
        "\(universe >> 8 & 0x7F):\(universe >> 4 & 0xF):\(universe & 0xF)"
    }

    static func text(_ bytes: ArraySlice<UInt8>) -> String {
        String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
}

/// Streaming ACN (ANSI E1.31): DMX512 in UDP packets on port 5568, one multicast group per universe.
public enum SACN {
    public static let port: UInt16 = 5568
    public static let maxUniverse = 63_999

    private static let identifier: [UInt8] = Array("ASC-E1.17".utf8) + [0, 0, 0]

    public struct Packet: Equatable, Sendable {
        public var universe: Int
        public var sequence: UInt8
        public var priority: UInt8
        public var sourceName: String
        /// 0 for ordinary DMX levels.
        public var startCode: UInt8
        public var data: [UInt8]
        /// The source says this is its last packet.
        public var terminated: Bool
        /// Preview data, not meant for live output.
        public var preview: Bool
    }

    /// Multicast group of a universe: 239.255.<high byte>.<low byte>.
    public static func multicastGroup(universe: Int) -> String {
        "239.255.\(universe >> 8 & 0xFF).\(universe & 0xFF)"
    }

    /// A data packet. `cid` identifies the sender and must stay the same for one source;
    /// it is cut or padded to 16 bytes.
    public static func data(universe: Int, sequence: UInt8, priority: UInt8 = 100, sourceName: String,
                            cid: [UInt8], data: [UInt8], terminated: Bool = false) -> Data {
        let levels = Array(data.prefix(512))
        let total = 126 + levels.count
        func flagsAndLength(from offset: Int) -> [UInt8] {
            let value = 0x7000 | (total - offset)
            return [UInt8(value >> 8), UInt8(value & 0xFF)]
        }
        let number = min(maxUniverse, max(1, universe))
        var name = Array(sourceName.utf8.prefix(63))
        name += [UInt8](repeating: 0, count: 64 - name.count)
        var sender = Array(cid.prefix(16))
        sender += [UInt8](repeating: 0, count: 16 - sender.count)

        var bytes: [UInt8] = [0x00, 0x10, 0x00, 0x00]
        bytes += identifier
        // Root layer.
        bytes += flagsAndLength(from: 16)
        bytes += [0, 0, 0, 4]
        bytes += sender
        // Framing layer.
        bytes += flagsAndLength(from: 38)
        bytes += [0, 0, 0, 2]
        bytes += name
        bytes += [min(200, priority), 0, 0, sequence, terminated ? 0x40 : 0,
                  UInt8(number >> 8), UInt8(number & 0xFF)]
        // DMP layer.
        bytes += flagsAndLength(from: 115)
        bytes += [0x02, 0xA1, 0x00, 0x00, 0x00, 0x01,
                  UInt8((levels.count + 1) >> 8), UInt8((levels.count + 1) & 0xFF), 0x00]
        bytes += levels
        return Data(bytes)
    }

    public static func parse(_ data: Data) -> Packet? {
        let bytes = [UInt8](data)
        guard bytes.count >= 126, Array(bytes[4..<16]) == identifier,
              Array(bytes[18..<22]) == [0, 0, 0, 4], Array(bytes[40..<44]) == [0, 0, 0, 2],
              bytes[117] == 0x02 else { return nil }
        let count = Int(bytes[123]) << 8 | Int(bytes[124])
        guard count >= 1 else { return nil }
        let slots = min(512, count - 1, bytes.count - 126)
        return Packet(universe: Int(bytes[113]) << 8 | Int(bytes[114]),
                      sequence: bytes[111],
                      priority: bytes[108],
                      sourceName: ArtNet.text(bytes[44..<108]),
                      startCode: bytes[125],
                      data: Array(bytes[126..<126 + slots]),
                      terminated: bytes[112] & 0x40 != 0,
                      preview: bytes[112] & 0x80 != 0)
    }
}

/// A list of universes typed as "1-8, 12, 20-21".
public enum UniverseList {
    public static func parse(_ text: String, range: ClosedRange<Int>, limit: Int = 256) -> [Int] {
        var found = Set<Int>()
        for part in text.split(whereSeparator: { $0 == "," || $0 == ";" || $0 == " " }) {
            let ends = part.split(separator: "-", omittingEmptySubsequences: true).compactMap { Int($0) }
            guard let first = ends.first else { continue }
            let last = ends.count > 1 ? ends[1] : first
            for universe in min(first, last)...max(first, last) where range.contains(universe) {
                found.insert(universe)
                if found.count >= limit { return found.sorted() }
            }
        }
        return found.sorted()
    }

    /// The shortest text for a sorted list: "1-8, 12".
    public static func text(_ universes: [Int]) -> String {
        var parts: [String] = []
        var run: (first: Int, last: Int)?
        func close(_ run: (first: Int, last: Int)) {
            parts.append(run.first == run.last ? "\(run.first)" : "\(run.first)-\(run.last)")
        }
        for universe in universes.sorted() {
            if let current = run, universe == current.last + 1 {
                run = (current.first, universe)
            } else {
                if let current = run { close(current) }
                run = (universe, universe)
            }
        }
        if let current = run { close(current) }
        return parts.joined(separator: ", ")
    }
}
