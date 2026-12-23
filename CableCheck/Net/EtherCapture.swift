import CableCheckCore
import Darwin
import Foundation

/// Reads Ethernet frames from one interface through the Berkeley Packet Filter, without taking
/// part in the traffic. This is how PTP is seen: the gPTP clock of Milan and AVB does not use IP
/// at all, and PTP over UDP is read this way so that its ports stay free for the programs on this
/// Mac that follow the clock. macOS lets a user do this only when /dev/bpf is opened up, which
/// the installer of Wireshark does.
final class EtherCapture {
    enum Failure: Equatable {
        case noPermission
        case failed(String)
    }

    let interface: String
    /// One whole frame, starting at the destination address. Called on the capture's queue.
    var onFrame: ((Data) -> Void)?
    /// The interface went away while it was read. Called once, on the capture's queue.
    var onFailure: ((String) -> Void)?

    private let queue: DispatchQueue
    private var source: DispatchSourceRead?
    private var descriptor: Int32 = -1

    init(interface: String) {
        self.interface = interface
        queue = DispatchQueue(label: "cablecheck.capture.\(interface)", qos: .userInitiated)
    }

    deinit { source?.cancel() }

    private static func linkAddresses(_ body: (String, UInt32, UnsafePointer<sockaddr>) -> Void) {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return }
        defer { freeifaddrs(list) }
        var cursor = list
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_LINK) else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            if name.hasPrefix("en") { body(name, entry.pointee.ifa_flags, address) }
        }
    }

    /// Ethernet interfaces that are up and have a link. Wi-Fi counts: it looks like Ethernet from here.
    static func interfaces() -> [String] {
        var names = Set<String>()
        linkAddresses { name, flags, _ in
            if flags & UInt32(IFF_UP) != 0, flags & UInt32(IFF_RUNNING) != 0, flags & UInt32(IFF_LOOPBACK) == 0 {
                names.insert(name)
            }
        }
        return names.filter(hasLink).sorted()
    }

    /// The Ethernet addresses of this Mac, as "AA:BB:CC:DD:EE:FF", to tell its own frames from others.
    static func hardwareAddresses() -> Set<String> {
        var result = Set<String>()
        linkAddresses { _, _, address in
            address.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { link in
                guard link.pointee.sdl_alen == 6 else { return }
                // Eight bytes of lengths and numbers, then the name, then the address.
                let start = 8 + Int(link.pointee.sdl_nlen)
                guard start + 6 <= Int(link.pointee.sdl_len) else { return }
                let bytes = UnsafeRawBufferPointer(start: UnsafeRawPointer(link), count: Int(link.pointee.sdl_len))
                result.insert(bytes[start..<(start + 6)].map { String(format: "%02X", $0) }.joined(separator: ":"))
            }
        }
        return result
    }

    /// False when the interface reports that no cable or network is connected.
    /// Unused ports count as running on a Mac, so the flags alone do not tell.
    private static func hasLink(_ name: String) -> Bool {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return true }
        defer { close(fd) }
        // struct ifmediareq: the name, then current, mask, status, active, count and a list.
        var request = [UInt8](repeating: 0, count: 48)
        request.replaceSubrange(0..<min(15, name.utf8.count), with: name.utf8.prefix(15))
        let getMedia: UInt = 0xC02C_6938
        guard ioctl(fd, getMedia, &request) == 0 else { return true }
        let status = UInt32(request[24]) | UInt32(request[25]) << 8 | UInt32(request[26]) << 16 | UInt32(request[27]) << 24
        let valid: UInt32 = 0x1, active: UInt32 = 0x2
        return status & valid == 0 || status & active != 0
    }

    // The requests are macros in C, which Swift does not see.
    private static func request(_ direction: UInt, _ number: UInt, _ size: Int) -> UInt {
        direction | (UInt(size) & 0x1FFF) << 16 | UInt(UInt8(ascii: "B")) << 8 | number
    }
    private static let void: UInt = 0x2000_0000
    private static let out: UInt = 0x4000_0000
    private static let into: UInt = 0x8000_0000
    private static let setBufferLength = request(out | into, 102, MemoryLayout<UInt32>.size)
    private static let getBufferLength = request(out, 102, MemoryLayout<UInt32>.size)
    private static let setFilter = request(into, 103, MemoryLayout<bpf_program>.size)
    private static let promiscuous = request(void, 105, 0)
    private static let getLinkType = request(out, 106, MemoryLayout<UInt32>.size)
    private static let getInterface = request(out, 107, MemoryLayout<ifreq>.size)
    private static let setInterface = request(into, 108, MemoryLayout<ifreq>.size)
    private static let immediate = request(into, 112, MemoryLayout<UInt32>.size)
    private static let seeSent = request(into, 119, MemoryLayout<UInt32>.size)

    /// Opens a capture device that is free. `denied` tells that the user may not.
    private static func openDevice() -> (descriptor: Int32, denied: Bool) {
        var denied = false
        for index in 0..<256 {
            let fd = open("/dev/bpf\(index)", O_RDONLY)
            if fd >= 0 { return (fd, false) }
            let code = errno
            if code == EACCES || code == EPERM { denied = true }
            // A device that is busy belongs to another program: try the next one.
            if code == ENOENT { break }
        }
        return (-1, denied)
    }

    /// Whether this user may capture at all. Does not depend on any interface.
    static func permitted() -> Bool {
        let device = openDevice()
        if device.descriptor >= 0 { close(device.descriptor) }
        return !device.denied
    }

    /// Starts reading the frames that `filter` lets through, those this Mac sends included.
    func start(filter: [PTP.FilterInstruction]) -> Failure? {
        stop()
        let device = EtherCapture.openDevice()
        let fd = device.descriptor
        guard fd >= 0 else { return device.denied ? .noPermission : .failed("No capture device is free") }

        func fail(_ what: String) -> Failure {
            let text = "\(what): \(String(cString: strerror(errno)))"
            close(fd)
            return .failed(text)
        }

        var length: UInt32 = 65_536
        _ = ioctl(fd, EtherCapture.setBufferLength, &length)

        var target = ifreq()
        withUnsafeMutableBytes(of: &target.ifr_name) { buffer in
            let name = Array(interface.utf8.prefix(buffer.count - 1))
            buffer.copyBytes(from: name)
        }
        guard ioctl(fd, EtherCapture.setInterface, &target) == 0 else { return fail("Cannot open \(interface)") }

        var linkType: UInt32 = 0
        guard ioctl(fd, EtherCapture.getLinkType, &linkType) == 0, linkType == UInt32(DLT_EN10MB) else {
            close(fd)
            return .failed("\(interface) is not Ethernet")
        }

        var yes: UInt32 = 1
        guard ioctl(fd, EtherCapture.immediate, &yes) == 0 else { return fail("Cannot read \(interface) live") }
        // What this Mac sends is read too: when a program on this Mac is the master, its Sync
        // never comes back from the network, and the clock would look as if it had no master.
        _ = ioctl(fd, EtherCapture.seeSent, &yes)
        // An adapter passes on multicast addresses it was not told about only in this mode.
        // Not every adapter can do it, and that is no reason to give up.
        _ = ioctl(fd, EtherCapture.promiscuous)

        var program = filter.map { bpf_insn(code: $0.code, jt: $0.jumpTrue, jf: $0.jumpFalse, k: $0.value) }
        let filtered: Int32 = program.withUnsafeMutableBufferPointer { instructions in
            var filter = bpf_program(bf_len: UInt32(instructions.count), bf_insns: instructions.baseAddress)
            return ioctl(fd, EtherCapture.setFilter, &filter)
        }
        guard filtered == 0 else { return fail("Cannot filter \(interface)") }

        guard ioctl(fd, EtherCapture.getBufferLength, &length) == 0, length > 0 else { return fail("Cannot read \(interface)") }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)

        var buffer = [UInt8](repeating: 0, count: Int(length))
        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        reader.setEventHandler { [weak self, weak reader] in
            let count = read(fd, &buffer, buffer.count)
            if count < 0 {
                let code = errno
                if code == EAGAIN || code == EINTR { return }
                // The interface is gone, an adapter that was unplugged for one. Reading stops
                // here; the owner starts a new capture when the interface is back.
                reader?.cancel()
                self?.onFailure?(String(cString: strerror(code)))
                return
            }
            guard count > 0 else { return }
            for frame in EtherCapture.frames(in: buffer[0..<count]) { self?.onFrame?(frame) }
        }
        reader.setCancelHandler { close(fd) }
        source = reader
        descriptor = fd
        reader.resume()
        return nil
    }

    func stop() {
        source?.cancel()
        source = nil
        descriptor = -1
    }

    /// False once the interface this capture reads from is gone, even if another one has taken its name.
    var isAttached: Bool {
        guard descriptor >= 0, let source else { return false }
        let fd = descriptor
        // On the capture's queue, where the device is closed: so it is still open while it is asked.
        return queue.sync {
            guard !source.isCancelled else { return false }
            var target = ifreq()
            return ioctl(fd, EtherCapture.getInterface, &target) == 0
        }
    }

    /// One read returns several frames, each behind a header that says how long it is.
    static func frames(in bytes: ArraySlice<UInt8>) -> [Data] {
        var frames: [Data] = []
        var offset = bytes.startIndex
        func long(_ at: Int) -> Int {
            Int(bytes[at]) | Int(bytes[at + 1]) << 8 | Int(bytes[at + 2]) << 16 | Int(bytes[at + 3]) << 24
        }
        // The header: time (8 bytes), captured length, original length, header length.
        while offset + 18 <= bytes.endIndex {
            let captured = long(offset + 8)
            let header = Int(bytes[offset + 16]) | Int(bytes[offset + 17]) << 8
            guard header >= 18, captured >= 0, offset + header + captured <= bytes.endIndex else { break }
            frames.append(Data(bytes[(offset + header)..<(offset + header + captured)]))
            // The next header starts on a boundary of four bytes.
            offset += (header + captured + 3) & ~3
        }
        return frames
    }
}
