import Foundation

/// How separate packets are marked in a TCP byte stream.
public enum StreamFraming: String, CaseIterable, Codable, Sendable {
    /// SLIP (RFC 1055) with an END byte before and after each packet. OSC 1.1.
    case slip
    /// A 4-byte big-endian size in front of each packet. OSC 1.0.
    case lengthPrefix

    private static let end: UInt8 = 0xC0
    private static let esc: UInt8 = 0xDB
    private static let escEnd: UInt8 = 0xDC
    private static let escEsc: UInt8 = 0xDD

    public func encode(_ packet: Data) -> Data {
        switch self {
        case .slip:
            var bytes: [UInt8] = [StreamFraming.end]
            bytes.reserveCapacity(packet.count + 8)
            for byte in packet {
                switch byte {
                case StreamFraming.end: bytes += [StreamFraming.esc, StreamFraming.escEnd]
                case StreamFraming.esc: bytes += [StreamFraming.esc, StreamFraming.escEsc]
                default: bytes.append(byte)
                }
            }
            bytes.append(StreamFraming.end)
            return Data(bytes)
        case .lengthPrefix:
            let size = UInt32(packet.count)
            return Data([UInt8(size >> 24), UInt8(size >> 16 & 0xFF), UInt8(size >> 8 & 0xFF), UInt8(size & 0xFF)]) + packet
        }
    }

    /// Takes the packets back out of a stream. Keeps what is left of an unfinished packet
    /// between calls, so use one per connection.
    public struct Decoder: Sendable {
        /// Largest packet that is accepted. A bigger size means the stream is not what was expected.
        public static let maxPacket = 1 << 20

        public let framing: StreamFraming
        private var buffer: [UInt8] = []
        private var escaped = false
        /// Set when data had to be thrown away because it did not fit the framing.
        public private(set) var lostSync = false

        public init(_ framing: StreamFraming) {
            self.framing = framing
        }

        public mutating func feed(_ data: Data) -> [Data] {
            var packets: [Data] = []
            switch framing {
            case .slip:
                for byte in data {
                    if escaped {
                        escaped = false
                        buffer.append(byte == StreamFraming.escEnd ? StreamFraming.end
                                      : byte == StreamFraming.escEsc ? StreamFraming.esc : byte)
                    } else if byte == StreamFraming.esc {
                        escaped = true
                    } else if byte == StreamFraming.end {
                        if !buffer.isEmpty { packets.append(Data(buffer)) }
                        buffer.removeAll(keepingCapacity: true)
                    } else {
                        buffer.append(byte)
                    }
                    if buffer.count > Decoder.maxPacket {
                        buffer.removeAll()
                        lostSync = true
                    }
                }
            case .lengthPrefix:
                buffer.append(contentsOf: data)
                var offset = 0
                while buffer.count - offset >= 4 {
                    let size = Int(buffer[offset]) << 24 | Int(buffer[offset + 1]) << 16
                        | Int(buffer[offset + 2]) << 8 | Int(buffer[offset + 3])
                    if size > Decoder.maxPacket {
                        buffer.removeAll()
                        offset = 0
                        lostSync = true
                        break
                    }
                    guard buffer.count - offset - 4 >= size else { break }
                    if size > 0 { packets.append(Data(buffer[offset + 4..<offset + 4 + size])) }
                    offset += 4 + size
                }
                if offset > 0 { buffer.removeFirst(offset) }
            }
            return packets
        }
    }
}

/// Typing and showing raw bytes.
public enum RawText {
    /// "48 65 6C", "0x48, 0x65" or "48656C". Nil when the text is not hex.
    public static func bytes(hex: String) -> [UInt8]? {
        var digits = ""
        let cleaned = hex.replacingOccurrences(of: "0x", with: " ").replacingOccurrences(of: "0X", with: " ")
        for part in cleaned.split(whereSeparator: { " ,;:\n\t".contains($0) }) {
            guard part.allSatisfy(\.isHexDigit) else { return nil }
            // A single digit between separators is one byte.
            digits += part.count % 2 == 1 ? "0" + part : String(part)
        }
        var bytes: [UInt8] = []
        var index = digits.startIndex
        while index < digits.endIndex {
            let next = digits.index(index, offsetBy: 2)
            guard let byte = UInt8(digits[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    /// Text as UTF-8, with the escapes \r \n \t \0 \\ and \xNN.
    public static func bytes(text: String) -> [UInt8] {
        var bytes: [UInt8] = []
        var iterator = Array(text.unicodeScalars).makeIterator()
        while let scalar = iterator.next() {
            guard scalar == "\\" else {
                bytes += Array(String(scalar).utf8)
                continue
            }
            guard let code = iterator.next() else {
                bytes.append(0x5C)
                break
            }
            switch code {
            case "r": bytes.append(0x0D)
            case "n": bytes.append(0x0A)
            case "t": bytes.append(0x09)
            case "0": bytes.append(0x00)
            case "\\": bytes.append(0x5C)
            case "x", "X":
                var digits = ""
                for _ in 0..<2 {
                    guard let digit = iterator.next() else { break }
                    digits.unicodeScalars.append(digit)
                }
                if digits.count == 2, digits.allSatisfy(\.isHexDigit), let byte = UInt8(digits, radix: 16) {
                    bytes.append(byte)
                } else {
                    // Not a complete \xNN: keep what was typed.
                    bytes += Array(("\\" + String(code) + digits).utf8)
                }
            default:
                bytes += Array(("\\" + String(code)).utf8)
            }
        }
        return bytes
    }

    /// Printable form: ASCII as it is, everything else as an escape.
    public static func printable(_ bytes: [UInt8]) -> String {
        var text = ""
        for byte in bytes {
            switch byte {
            case 0x0D: text += "\\r"
            case 0x0A: text += "\\n"
            case 0x09: text += "\\t"
            case 0x5C: text += "\\\\"
            case 0x20...0x7E: text.unicodeScalars.append(Unicode.Scalar(byte))
            default: text += String(format: "\\x%02X", byte)
            }
        }
        return text
    }
}
