import Foundation

public enum OSCArgument: Equatable, Sendable {
    case int(Int32)
    case float(Float)
    case string(String)
    case blob(Data)
    case bool(Bool)
    case null
    case impulse
    case double(Double)
    case int64(Int64)
    case timetag(UInt64)

    /// Numeric value, when the argument has one.
    public var number: Double? {
        switch self {
        case .int(let v): return Double(v)
        case .float(let v): return Double(v)
        case .double(let v): return v
        case .int64(let v): return Double(v)
        case .bool(let v): return v ? 1 : 0
        default: return nil
        }
    }

    public var text: String {
        switch self {
        case .int(let v): return "i:\(v)"
        case .float(let v): return "f:" + String(format: "%.4g", v)
        case .string(let v): return "s:\"\(v)\""
        case .blob(let v): return "b:\(v.count) bytes"
        case .bool(let v): return v ? "T" : "F"
        case .null: return "N"
        case .impulse: return "I"
        case .double(let v): return "d:" + String(format: "%.6g", v)
        case .int64(let v): return "h:\(v)"
        case .timetag(let v): return "t:\(v)"
        }
    }
}

public struct OSCMessage: Equatable, Sendable {
    public var address: String
    public var arguments: [OSCArgument]

    public init(address: String, arguments: [OSCArgument] = []) {
        self.address = address
        self.arguments = arguments
    }

    public var firstNumber: Double? {
        arguments.lazy.compactMap(\.number).first
    }

    public var text: String {
        arguments.isEmpty ? address : address + "  " + arguments.map(\.text).joined(separator: "  ")
    }
}

public enum OSCError: Error {
    case malformed
}

public enum OSCCodec {
    public static func encode(_ message: OSCMessage) -> Data {
        var data = Data()
        appendString(message.address, to: &data)
        var tags = ","
        var payload = Data()
        for argument in message.arguments {
            switch argument {
            case .int(let v):
                tags += "i"
                appendBigEndian(UInt32(bitPattern: v), to: &payload)
            case .float(let v):
                tags += "f"
                appendBigEndian(v.bitPattern, to: &payload)
            case .string(let v):
                tags += "s"
                appendString(v, to: &payload)
            case .blob(let v):
                tags += "b"
                appendBigEndian(UInt32(v.count), to: &payload)
                payload.append(v)
                pad(&payload)
            case .bool(let v):
                tags += v ? "T" : "F"
            case .null:
                tags += "N"
            case .impulse:
                tags += "I"
            case .double(let v):
                tags += "d"
                appendBigEndian(v.bitPattern, to: &payload)
            case .int64(let v):
                tags += "h"
                appendBigEndian(UInt64(bitPattern: v), to: &payload)
            case .timetag(let v):
                tags += "t"
                appendBigEndian(v, to: &payload)
            }
        }
        appendString(tags, to: &data)
        data.append(payload)
        return data
    }

    /// Decodes a datagram. Bundles are flattened into their messages.
    public static func decode(_ data: Data) throws -> [OSCMessage] {
        var messages: [OSCMessage] = []
        try decode([UInt8](data), depth: 0, into: &messages)
        return messages
    }

    private static func decode(_ bytes: [UInt8], depth: Int, into messages: inout [OSCMessage]) throws {
        guard depth < 8, !bytes.isEmpty else { throw OSCError.malformed }
        var reader = Reader(bytes: bytes)
        if bytes[0] == UInt8(ascii: "#") {
            guard try reader.string() == "#bundle" else { throw OSCError.malformed }
            _ = try reader.uint64()
            while !reader.atEnd {
                let size = Int(try reader.uint32())
                try decode(try reader.take(size), depth: depth + 1, into: &messages)
            }
            return
        }
        let address = try reader.string()
        guard address.hasPrefix("/") else { throw OSCError.malformed }
        guard !reader.atEnd else {
            messages.append(OSCMessage(address: address))
            return
        }
        let tags = try reader.string()
        guard tags.hasPrefix(",") else { throw OSCError.malformed }
        var arguments: [OSCArgument] = []
        for tag in tags.dropFirst() {
            switch tag {
            case "i": arguments.append(.int(Int32(bitPattern: try reader.uint32())))
            case "f": arguments.append(.float(Float(bitPattern: try reader.uint32())))
            case "s", "S": arguments.append(.string(try reader.string()))
            case "b":
                let size = Int(try reader.uint32())
                arguments.append(.blob(Data(try reader.take(size))))
                try reader.align()
            case "T": arguments.append(.bool(true))
            case "F": arguments.append(.bool(false))
            case "N": arguments.append(.null)
            case "I": arguments.append(.impulse)
            case "d": arguments.append(.double(Double(bitPattern: try reader.uint64())))
            case "h": arguments.append(.int64(Int64(bitPattern: try reader.uint64())))
            case "t": arguments.append(.timetag(try reader.uint64()))
            case "c", "r", "m": arguments.append(.int(Int32(bitPattern: try reader.uint32())))
            case "[", "]": continue
            default: throw OSCError.malformed
            }
        }
        messages.append(OSCMessage(address: address, arguments: arguments))
    }

    private struct Reader {
        let bytes: [UInt8]
        var offset = 0

        var atEnd: Bool { offset >= bytes.count }

        mutating func take(_ count: Int) throws -> [UInt8] {
            guard count >= 0, offset + count <= bytes.count else { throw OSCError.malformed }
            defer { offset += count }
            return Array(bytes[offset..<offset + count])
        }

        mutating func align() throws {
            offset = (offset + 3) & ~3
            guard offset <= bytes.count else { throw OSCError.malformed }
        }

        mutating func string() throws -> String {
            guard let end = bytes[offset...].firstIndex(of: 0) else { throw OSCError.malformed }
            guard let value = String(bytes: bytes[offset..<end], encoding: .utf8) else { throw OSCError.malformed }
            offset = end + 1
            try align()
            return value
        }

        mutating func uint32() throws -> UInt32 {
            try take(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        }

        mutating func uint64() throws -> UInt64 {
            try take(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        }
    }

    private static func pad(_ data: inout Data) {
        while data.count % 4 != 0 { data.append(0) }
    }

    private static func appendString(_ string: String, to data: inout Data) {
        data.append(contentsOf: Array(string.utf8))
        data.append(0)
        pad(&data)
    }

    private static func appendBigEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }
}
