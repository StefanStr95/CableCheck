import Darwin
import Foundation

/// An IPv4 network interface that is up.
struct NetInterface {
    let name: String
    let address: in_addr
    let broadcast: in_addr?
    let isLoopback: Bool
    let supportsMulticast: Bool

    var addressText: String { NetInterface.text(address) }

    static func text(_ address: in_addr) -> String {
        var value = address
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &value, &text, socklen_t(INET_ADDRSTRLEN))
        return String(cString: text)
    }

    static func all() -> [NetInterface] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var result: [NetInterface] = []
        var cursor = list
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let flags = entry.pointee.ifa_flags
            guard let raw = entry.pointee.ifa_addr, raw.pointee.sa_family == sa_family_t(AF_INET),
                  flags & UInt32(IFF_UP) != 0 else { continue }
            let address = raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var broadcast: in_addr?
            if flags & UInt32(IFF_BROADCAST) != 0, let destination = entry.pointee.ifa_dstaddr {
                broadcast = destination.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            }
            result.append(NetInterface(name: String(cString: entry.pointee.ifa_name), address: address,
                                       broadcast: broadcast,
                                       isLoopback: flags & UInt32(IFF_LOOPBACK) != 0,
                                       supportsMulticast: flags & UInt32(IFF_MULTICAST) != 0))
        }
        return result
    }
}

/// One UDP socket for sending and receiving, so replies to our source port arrive too.
final class UDPSocket {
    /// Data and the sender as "address:port". Called on the socket's queue.
    var onReceive: ((Data, String) -> Void)?
    /// Data, the sender and the name of the interface the packet arrived on. Called in place of
    /// `onReceive` on a socket that was opened with `withInterface`.
    var onReceiveOn: ((Data, String, String) -> Void)?
    var onError: ((String) -> Void)?

    private let queue: DispatchQueue
    private var descriptor: Int32 = -1
    private var source: DispatchSourceRead?
    private var resolved: [String: in_addr] = [:]
    private var buffer = [UInt8](repeating: 0, count: 65_536)
    private var control = [UInt8](repeating: 0, count: 256)
    private var interfaceNames: [Int: String] = [:]
    private var interfaces: [NetInterface] = []
    private var interfacesRead: UInt64 = 0
    private var memberships: [String: (group: in_addr, interface: in_addr)] = [:]
    private var wantedGroups: [String] = []
    private var lastErrors: [String: UInt64] = [:]

    init(label: String = "cablecheck.udp") {
        queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    /// Opens the socket and binds it to `port`. Returns an error text when binding failed;
    /// the socket can still send in that case. With `shared` other programs may listen on
    /// the same port at the same time, which is usual for Art-Net and sACN. With `withInterface`
    /// every packet comes with the interface it arrived on, through `onReceiveOn`.
    func open(port: UInt16, shared: Bool = false, withInterface: Bool = false) -> String? {
        close()
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return String(cString: strerror(errno)) }
        var yes: Int32 = 1
        let size = socklen_t(MemoryLayout<Int32>.size)
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, size)
        if shared {
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, size)
            setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, size)
        }
        if withInterface { setsockopt(fd, IPPROTO_IP, IP_RECVIF, &yes, size) }
        var space: Int32 = 1 << 20
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &space, size)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)

        var failure: String?
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if bound != 0 { failure = String(cString: strerror(errno)) }

        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        reader.setEventHandler { [weak self] in
            if withInterface { self?.readWithInterface(fd) } else { self?.read(fd) }
        }
        reader.setCancelHandler { Darwin.close(fd) }
        queue.sync {
            descriptor = fd
            source = reader
            memberships = [:]
            joinWanted()
        }
        reader.resume()
        return failure
    }

    func close() {
        queue.sync {
            source?.cancel()
            source = nil
            descriptor = -1
            memberships = [:]
        }
    }

    private func read(_ fd: Int32) {
        while true {
            var sender = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &sender) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buffer, buffer.count, 0, $0, &length)
                }
            }
            guard count > 0 else { return }
            onReceive?(Data(buffer[0..<count]), "\(NetInterface.text(sender.sin_addr)):\(UInt16(bigEndian: sender.sin_port))")
        }
    }

    /// Like `read`, and asks the system which interface each packet arrived on.
    private func readWithInterface(_ fd: Int32) {
        while true {
            var sender = sockaddr_in()
            var index = 0
            let count: Int = buffer.withUnsafeMutableBytes { data in
                control.withUnsafeMutableBytes { extra in
                    withUnsafeMutablePointer(to: &sender) { name in
                        var part = iovec(iov_base: data.baseAddress, iov_len: data.count)
                        return withUnsafeMutablePointer(to: &part) { parts in
                            var header = msghdr()
                            header.msg_name = UnsafeMutableRawPointer(name)
                            header.msg_namelen = socklen_t(MemoryLayout<sockaddr_in>.size)
                            header.msg_iov = parts
                            header.msg_iovlen = 1
                            header.msg_control = extra.baseAddress
                            header.msg_controllen = socklen_t(extra.count)
                            let count = recvmsg(fd, &header, 0)
                            if count > 0 {
                                let filled = min(extra.count, Int(header.msg_controllen))
                                index = UDPSocket.interfaceIndex(in: UnsafeRawBufferPointer(rebasing: extra[0..<filled]))
                            }
                            return count
                        }
                    }
                }
            }
            guard count > 0 else { return }
            onReceiveOn?(Data(buffer[0..<count]), "\(NetInterface.text(sender.sin_addr)):\(UInt16(bigEndian: sender.sin_port))",
                         interfaceName(index))
        }
    }

    /// The interface index in the extra data of a received packet, 0 when there is none.
    /// Each entry starts with its length, a level and a type, and is padded to four bytes.
    static func interfaceIndex(in control: UnsafeRawBufferPointer) -> Int {
        var offset = 0
        while offset + 12 <= control.count {
            let length = Int(control.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            let level = control.loadUnaligned(fromByteOffset: offset + 4, as: Int32.self)
            let type = control.loadUnaligned(fromByteOffset: offset + 8, as: Int32.self)
            guard length >= 12, offset + length <= control.count else { break }
            // The data is a link address: its length, its family, then the index.
            if level == IPPROTO_IP, type == IP_RECVIF, length >= 16 {
                return Int(control.loadUnaligned(fromByteOffset: offset + 14, as: UInt16.self))
            }
            offset += (length + 3) & ~3
        }
        return 0
    }

    private func interfaceName(_ index: Int) -> String {
        guard index > 0 else { return "" }
        if let known = interfaceNames[index] { return known }
        var text = [CChar](repeating: 0, count: Int(IF_NAMESIZE) + 1)
        let name = if_indextoname(UInt32(index), &text) == nil ? "" : String(cString: text)
        interfaceNames[index] = name
        return name
    }

    // MARK: Sending

    func send(_ data: Data, host: String, port: UInt16) {
        queue.async { [self] in
            guard descriptor >= 0 else { return }
            guard let target = resolve(host) else {
                report("Cannot resolve \(host)")
                return
            }
            transmit(data, to: target, port: port, label: "\(host):\(port)")
        }
    }

    /// Sends to the broadcast address of every network, or to this Mac alone when there is no network.
    func sendBroadcast(_ data: Data, port: UInt16) {
        queue.async { [self] in
            guard descriptor >= 0 else { return }
            let targets = currentInterfaces().filter { !$0.isLoopback }.compactMap(\.broadcast)
            if targets.isEmpty {
                transmit(data, to: in_addr(s_addr: INADDR_LOOPBACK.bigEndian), port: port, label: "127.0.0.1:\(port)")
            }
            for target in targets {
                transmit(data, to: target, port: port, label: "\(NetInterface.text(target)):\(port)")
            }
        }
    }

    /// Sends to a multicast group on every network, or on the loopback interface when there is no network.
    func sendMulticast(_ data: Data, group: String, port: UInt16) {
        queue.async { [self] in
            guard descriptor >= 0, let target = resolve(group) else { return }
            let all = currentInterfaces().filter(\.supportsMulticast)
            let real = all.filter { !$0.isLoopback }
            for interface in real.isEmpty ? all : real {
                var address = interface.address
                setsockopt(descriptor, IPPROTO_IP, IP_MULTICAST_IF, &address, socklen_t(MemoryLayout<in_addr>.size))
                transmit(data, to: target, port: port, label: "\(group):\(port) on \(interface.name)")
            }
        }
    }

    private func transmit(_ data: Data, to target: in_addr, port: UInt16, label: String) {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = target
        let sent = data.withUnsafeBytes { bytes in
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(descriptor, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        if sent < 0 { report("Send to \(label) failed: \(String(cString: strerror(errno)))") }
    }

    /// The same error is reported once every few seconds at most, since streams send many packets a second.
    private func report(_ text: String) {
        let now = mach_absolute_time()
        if let last = lastErrors[text], HostTime.elapsed(from: last, to: now) < 3 { return }
        if lastErrors.count > 50 { lastErrors.removeAll() }
        lastErrors[text] = now
        onError?(text)
    }

    private func resolve(_ host: String) -> in_addr? {
        if let cached = resolved[host] { return cached }
        var address = in_addr()
        if inet_pton(AF_INET, host, &address) == 1 {
            resolved[host] = address
            return address
        }
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return nil }
        defer { freeaddrinfo(result) }
        guard let raw = first.pointee.ai_addr else { return nil }
        address = raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
        resolved[host] = address
        return address
    }

    private func currentInterfaces() -> [NetInterface] {
        let now = mach_absolute_time()
        if interfaces.isEmpty || HostTime.elapsed(from: interfacesRead, to: now) > 3 {
            interfaces = NetInterface.all()
            interfacesRead = now
        }
        return interfaces
    }

    // MARK: Multicast groups

    /// The groups to listen to, on every interface. Call again from time to time so a network
    /// that appeared later is joined as well.
    func setMulticastGroups(_ groups: [String]) {
        queue.async { [self] in
            wantedGroups = groups
            joinWanted()
        }
    }

    private func joinWanted() {
        guard descriptor >= 0 else { return }
        interfaces = NetInterface.all()
        interfacesRead = mach_absolute_time()
        // An adapter that was plugged in again may have got another number.
        interfaceNames = [:]
        var wanted: [String: (group: in_addr, interface: in_addr)] = [:]
        for group in wantedGroups {
            var address = in_addr()
            guard inet_pton(AF_INET, group, &address) == 1 else { continue }
            for interface in interfaces where interface.supportsMulticast {
                wanted["\(group)@\(interface.addressText)"] = (address, interface.address)
            }
        }
        let size = socklen_t(MemoryLayout<ip_mreq>.size)
        for (key, pair) in memberships where wanted[key] == nil {
            var request = ip_mreq(imr_multiaddr: pair.group, imr_interface: pair.interface)
            setsockopt(descriptor, IPPROTO_IP, IP_DROP_MEMBERSHIP, &request, size)
            memberships[key] = nil
        }
        // Every group is asked for again each time, also the ones already joined: when an adapter
        // is taken away and comes back with the same address, the system has dropped the group
        // without a word. Joining twice does no harm, it is answered with "address in use".
        for (key, pair) in wanted {
            var request = ip_mreq(imr_multiaddr: pair.group, imr_interface: pair.interface)
            if setsockopt(descriptor, IPPROTO_IP, IP_ADD_MEMBERSHIP, &request, size) == 0 || errno == EADDRINUSE {
                memberships[key] = pair
            } else {
                memberships[key] = nil
            }
        }
    }

    // MARK: This Mac

    /// Addresses other devices reach this Mac at, as "address (interface)".
    static func localAddresses() -> [String] {
        NetInterface.all().filter { !$0.isLoopback }.map { "\($0.addressText) (\($0.name))" }
    }
}
