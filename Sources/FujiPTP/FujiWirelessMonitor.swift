import Foundation

/// Watches every channel Fujifilm might use, all at once, and records what
/// actually happens.
///
/// The camera brings its access point up and then takes it down again a few
/// seconds later if nothing has announced itself — that teardown is what the
/// body reports as "please ensure that FUJIFILM digital app is installed in
/// smartphone", and it is why a join that takes seven seconds keeps missing the
/// window. Rather than guess which of the two published models the GFX100RF
/// follows (we dial the camera, or the camera dials us), this runs both:
///
///   * UDP listeners on 51540/51541/51542/51562 and TCP listeners on
///     51540/51541/51542/51560, answering each the way libfuji's discovery.c
///     answers it.
///   * A PCSS `DISCOVERY` datagram broadcast every second, which is how a
///     client advertises itself for wireless tethering.
///   * A probe of TCP 55740 every second, which is the direct XApp path.
///
/// Everything is timestamped to one log, so a single run says which channel the
/// camera used — or that it used none.
public final class FujiWirelessMonitor {

    public struct Sighting {
        public let at: Date
        public let channel: String
        public let text: String
    }

    public var onLog: ((String) -> Void)?
    /// Set when TCP 55740 accepts, which is the signal to start a PTP session.
    public private(set) var ptpPortOpen = false
    public private(set) var sightings: [Sighting] = []

    private var udpSockets: [UInt16: Int32] = [:]
    private var tcpSockets: [UInt16: Int32] = [:]
    private var broadcastSocket: Int32 = -1
    private let lock = NSLock()
    private var started = Date()

    private let udpPorts: [UInt16] = [51540, 51541, 51542, 51562]
    private let tcpPorts: [UInt16] = [51540, 51541, 51542, 51560]

    public init() {}
    deinit { stop() }

    private func log(_ channel: String, _ text: String) {
        let stamp = String(format: "%6.2fs", Date().timeIntervalSince(started))
        lock.lock()
        sightings.append(Sighting(at: Date(), channel: channel, text: text))
        lock.unlock()
        onLog?("[\(stamp)] \(channel): \(text)")
    }

    // MARK: - Setup

    /// Opens every listener. Call this BEFORE triggering the access point over
    /// BLE so nothing is missed during the camera's short window.
    public func start() {
        started = Date()
        for port in udpPorts {
            let s = socket(AF_INET, SOCK_DGRAM, 0)
            guard s >= 0 else { continue }
            var yes: Int32 = 1
            setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(s, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(s, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = INADDR_ANY
            let ok = withUnsafePointer(to: &addr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if ok == 0 {
                _ = fcntl(s, F_SETFL, fcntl(s, F_GETFL, 0) | O_NONBLOCK)
                udpSockets[port] = s
            } else {
                Darwin.close(s)
                log("setup", "could not bind UDP \(port) (errno \(errno))")
            }
        }
        for port in tcpPorts {
            let s = socket(AF_INET, SOCK_STREAM, 0)
            guard s >= 0 else { continue }
            var yes: Int32 = 1
            setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = INADDR_ANY
            let ok = withUnsafePointer(to: &addr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if ok == 0, listen(s, 5) == 0 {
                _ = fcntl(s, F_SETFL, fcntl(s, F_GETFL, 0) | O_NONBLOCK)
                tcpSockets[port] = s
            } else {
                Darwin.close(s)
                log("setup", "could not listen on TCP \(port) (errno \(errno))")
            }
        }
        broadcastSocket = socket(AF_INET, SOCK_DGRAM, 0)
        if broadcastSocket >= 0 {
            var yes: Int32 = 1
            setsockopt(broadcastSocket, SOL_SOCKET, SO_BROADCAST, &yes,
                       socklen_t(MemoryLayout<Int32>.size))
            // Pin to WiFi. Left to the routing table the announcement leaves by
            // the wired interface — which shares the camera's 192.168.0.x range
            // — and the camera never hears it.
            var ifIndex = if_nametoindex("en0")
            if ifIndex != 0 {
                setsockopt(broadcastSocket, IPPROTO_IP, IP_BOUND_IF, &ifIndex,
                           socklen_t(MemoryLayout<UInt32>.size))
            }
        }
        log("setup", "udp \(udpSockets.keys.sorted()) tcp \(tcpSockets.keys.sorted())")
    }

    public func stop() {
        udpSockets.values.forEach { Darwin.close($0) }
        tcpSockets.values.forEach { Darwin.close($0) }
        if broadcastSocket >= 0 { Darwin.close(broadcastSocket) }
        udpSockets.removeAll(); tcpSockets.removeAll(); broadcastSocket = -1
    }

    // MARK: - Local address

    /// Every IPv4 address this Mac holds, used to recognise our own datagrams
    /// coming back to us — the wired interface echoes the broadcast, and
    /// logging that as a camera sighting would be a lie.
    public static func allLocalAddresses() -> Set<String> {
        var found = Set<String>()
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let start = head else { return found }
        defer { freeifaddrs(head) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = start
        while let entry = cursor {
            if let sa = entry.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) {
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &buffer,
                               socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                    found.insert(String(cString: buffer))
                }
            }
            cursor = entry.pointee.ifa_next
        }
        return found
    }

    /// Our address on the WiFi interface, which is what we advertise.
    public static func localAddress(interface: String = "en0") -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let start = head else { return nil }
        defer { freeifaddrs(head) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = start
        while let entry = cursor {
            let name = String(cString: entry.pointee.ifa_name)
            if name == interface, let sa = entry.pointee.ifa_addr,
               sa.pointee.sa_family == sa_family_t(AF_INET) {
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &buffer,
                               socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                    return String(cString: buffer)
                }
            }
            cursor = entry.pointee.ifa_next
        }
        return nil
    }

    // MARK: - Advertising

    /// The datagram a tethering client sends to announce itself. libfuji aims
    /// this at a hardcoded 192.168.1.255; we derive the broadcast address from
    /// whatever subnet the camera actually handed us, and also send to the
    /// global broadcast address so a different subnet cannot hide it.
    private func broadcastPCSS(from localIP: String) {
        guard broadcastSocket >= 0 else { return }
        let message = """
        DISCOVERY * HTTP/1.1\r
        HOST: \(localIP)\r
        MX: 5\r
        SERVICE: PCSS/1.0\r

        """
        var targets = ["255.255.255.255"]
        var parts = localIP.split(separator: ".").map(String.init)
        if parts.count == 4 { parts[3] = "255"; targets.append(parts.joined(separator: ".")) }
        targets.append("192.168.1.255")   // libfuji's hardcoded target, just in case
        for target in Set(targets) {
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(51562).bigEndian
            inet_pton(AF_INET, target, &addr.sin_addr)
            _ = message.withCString { cstr in
                withUnsafePointer(to: &addr) { p in
                    p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(broadcastSocket, cstr, strlen(cstr), 0, $0,
                               socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
    }

    // MARK: - Main loop

    /// Runs until the PTP port opens or the deadline passes. Returns true if
    /// TCP 55740 became reachable.
    @discardableResult
    public func run(seconds: TimeInterval, interface: String = "en0") -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        var lastBroadcast = Date.distantPast
        var lastProbe = Date.distantPast
        var lastAddress: String?

        while Date() < deadline {
            // Note address changes: joining the camera's AP shows up here.
            let address = Self.localAddress(interface: interface)
            if address != lastAddress {
                log("iface", "\(interface) address \(address ?? "none")")
                lastAddress = address
            }

            var fds = [pollfd]()
            var kinds = [(String, UInt16, Bool)]()   // channel, port, isTCP
            for (port, s) in udpSockets.sorted(by: { $0.key < $1.key }) {
                fds.append(pollfd(fd: s, events: Int16(POLLIN), revents: 0))
                kinds.append(("udp\(port)", port, false))
            }
            for (port, s) in tcpSockets.sorted(by: { $0.key < $1.key }) {
                fds.append(pollfd(fd: s, events: Int16(POLLIN), revents: 0))
                kinds.append(("tcp\(port)", port, true))
            }

            let ready = poll(&fds, nfds_t(fds.count), 250)
            if ready > 0 {
                for (index, entry) in fds.enumerated() where entry.revents & Int16(POLLIN) != 0 {
                    let (channel, port, isTCP) = kinds[index]
                    if isTCP {
                        handleTCP(entry.fd, port: port, channel: channel)
                    } else {
                        handleUDP(entry.fd, port: port, channel: channel)
                    }
                }
            }

            if let address, Date().timeIntervalSince(lastBroadcast) > 1 {
                broadcastPCSS(from: address)
                lastBroadcast = Date()
            }

            if Date().timeIntervalSince(lastProbe) > 1 {
                lastProbe = Date()
                if probePTP(interface: interface) {
                    log("tcp55740", "OPEN — camera is accepting PTP")
                    ptpPortOpen = true
                    return true
                }
            }
        }
        return false
    }

    private func handleUDP(_ fd: Int32, port: UInt16, channel: String) {
        var buffer = [UInt8](repeating: 0, count: 2048)
        var from = sockaddr_in()
        var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = withUnsafeMutablePointer(to: &from) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                recvfrom(fd, &buffer, buffer.count, 0, $0, &fromLen)
            }
        }
        guard n > 0 else { return }
        var ip = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &from.sin_addr, &ip, socklen_t(INET_ADDRSTRLEN))
        let sender = String(cString: ip)
        // Ignore our own broadcast coming back on any interface.
        if Self.allLocalAddresses().contains(sender) { return }
        let text = String(decoding: buffer[0..<n], as: UTF8.self)
            .replacingOccurrences(of: "\r\n", with: " | ")
        log(channel, "from \(sender): \(text)")
    }

    private func handleTCP(_ fd: Int32, port: UInt16, channel: String) {
        var from = sockaddr_in()
        var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let client = withUnsafeMutablePointer(to: &from) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                accept(fd, $0, &fromLen)
            }
        }
        guard client >= 0 else { return }
        defer { Darwin.close(client) }
        var ip = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &from.sin_addr, &ip, socklen_t(INET_ADDRSTRLEN))
        log(channel, "connection from \(String(cString: ip))")

        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var buffer = [UInt8](repeating: 0, count: 2048)
        let n = recv(client, &buffer, buffer.count, 0)
        if n > 0 {
            let text = String(decoding: buffer[0..<n], as: UTF8.self)
                .replacingOccurrences(of: "\r\n", with: " | ")
            log(channel, "said: \(text)")
        }
        // Answer the way libfuji does, so the camera proceeds rather than
        // giving up on us.
        let reply: String
        switch port {
        case 51542: reply = "HTTP/1.1 200 OK\r\nFOLDER: guest\r\nServiceName: PCAUTOSAVE/1.0\r\n"
        default:    reply = "HTTP/1.1 200 OK\r\n"
        }
        _ = reply.withCString { send(client, $0, strlen($0), 0) }
        log(channel, "answered 200 OK")
    }

    /// Sends one datagram at an address purely so the kernel has to resolve it.
    /// Nothing needs to answer at the UDP level: the ARP exchange that has to
    /// happen first is the whole point, and its result lands in the cache.
    public static func sendProbe(to ip: String, interface: String) {
        let s = socket(AF_INET, SOCK_DGRAM, 0)
        guard s >= 0 else { return }
        defer { Darwin.close(s) }
        var ifIndex = if_nametoindex(interface)
        if ifIndex != 0 {
            setsockopt(s, IPPROTO_IP, IP_BOUND_IF, &ifIndex, socklen_t(MemoryLayout<UInt32>.size))
        }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(9).bigEndian     // discard
        inet_pton(AF_INET, ip, &addr.sin_addr)
        var byte: UInt8 = 0
        _ = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                sendto(s, &byte, 1, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    /// Which addresses on our /24 are actually alive.
    ///
    /// Assuming the camera sits at 192.168.0.1 because libfuji says so is how a
    /// scan ends up reporting "nothing is open" when the truth is "nothing was
    /// ever reached". This pings the whole subnet and then reads the ARP cache,
    /// which answers at layer 2 and so works even for a host that refuses
    /// everything above it.
    public static func liveHosts(interface: String = "en0") -> [(ip: String, mac: String)] {
        guard let local = localAddress(interface: interface) else { return [] }
        var octets = local.split(separator: ".").map(String.init)
        guard octets.count == 4 else { return [] }

        let group = DispatchGroup()
        let queue = DispatchQueue(label: "dev.junsu.fujikit.hosts", attributes: .concurrent)
        let limiter = DispatchSemaphore(value: 32)
        for host in 1...254 {
            octets[3] = String(host)
            let ip = octets.joined(separator: ".")
            if ip == local { continue }
            limiter.wait()
            group.enter()
            queue.async {
                defer { limiter.signal(); group.leave() }
                // Sent from inside this process rather than by spawning ping.
                // Local Network access is granted per application, and a helper
                // binary we launch is judged separately — the pings came back
                // "no route to host" for that reason alone, which read as an
                // empty network when the network was fine.
                sendProbe(to: ip, interface: interface)
            }
        }
        group.wait()
        // Sending returns as soon as the datagram is queued; the ARP reply it
        // provokes arrives a moment later. Reading the cache immediately finds
        // only half-finished entries and reports an empty network.
        Thread.sleep(forTimeInterval: 2)

        // Whatever answered at layer 2 is now in the cache, ping reply or not.
        // Reading it means running `arp`, which iOS has no way to do — this is
        // diagnostic tooling for the Mac harness only.
        #if os(macOS)
        let arp = Process()
        arp.launchPath = "/usr/sbin/arp"
        arp.arguments = ["-an"]
        let pipe = Pipe()
        arp.standardOutput = pipe
        arp.standardError = FileHandle.nullDevice
        try? arp.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        arp.waitUntilExit()

        var found: [(String, String)] = []
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n")
        where line.contains("on \(interface)") && !line.contains("incomplete") {
            let fields = line.split(separator: " ")
            guard let atIndex = fields.firstIndex(of: "at"), atIndex + 1 < fields.count,
                  let ipField = fields.first(where: { $0.hasPrefix("(") })
            else { continue }
            let ip = ipField.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
            found.append((ip, String(fields[atIndex + 1])))
        }
        return found
        #else
        return []
        #endif
    }

    /// Which of `ports` the host answers on, probed over `interface`.
    ///
    /// Bound to the interface rather than left to the routing table: the
    /// camera's access point and a typical home LAN both serve 192.168.0.x, and
    /// unbound probes end up interrogating the router instead.
    public static func scan(host: String = "192.168.0.1", ports: [UInt16],
                            interface: String = "en0",
                            timeout: TimeInterval = 0.6,
                            concurrency: Int = 64,
                            onProgress: ((Int, Int) -> Void)? = nil) -> [UInt16] {
        var open: [UInt16] = []
        let lock = NSLock()
        var done = 0
        let group = DispatchGroup()
        let limiter = DispatchSemaphore(value: concurrency)
        let queue = DispatchQueue(label: "dev.junsu.fujikit.scan", attributes: .concurrent)

        for port in ports {
            limiter.wait()
            group.enter()
            queue.async {
                defer { limiter.signal(); group.leave() }
                if probe(host: host, port: port, interface: interface, timeout: timeout) {
                    lock.lock(); open.append(port); lock.unlock()
                }
                lock.lock()
                done += 1
                let count = done
                lock.unlock()
                if count % 2000 == 0 { onProgress?(count, ports.count) }
            }
        }
        group.wait()
        return open.sorted()
    }

    /// One connection attempt, true when the host accepts.
    public static func probe(host: String, port: UInt16, interface: String,
                             timeout: TimeInterval) -> Bool {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { return false }
        defer { Darwin.close(s) }
        var ifIndex = if_nametoindex(interface)
        if ifIndex != 0 {
            setsockopt(s, IPPROTO_IP, IP_BOUND_IF, &ifIndex, socklen_t(MemoryLayout<UInt32>.size))
        }
        _ = fcntl(s, F_SETFL, fcntl(s, F_GETFL, 0) | O_NONBLOCK)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &addr.sin_addr)
        let rc = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, Int32(timeout * 1000)) == 1 else { return false }
        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(s, SOL_SOCKET, SO_ERROR, &soError, &len)
        return soError == 0
    }

    private func probePTP(interface: String) -> Bool {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { return false }
        defer { Darwin.close(s) }
        var ifIndex = if_nametoindex(interface)
        if ifIndex != 0 {
            setsockopt(s, IPPROTO_IP, IP_BOUND_IF, &ifIndex, socklen_t(MemoryLayout<UInt32>.size))
        }
        _ = fcntl(s, F_SETFL, fcntl(s, F_GETFL, 0) | O_NONBLOCK)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(55740).bigEndian
        inet_pton(AF_INET, "192.168.0.1", &addr.sin_addr)
        let rc = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, 400) == 1 else { return false }
        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(s, SOL_SOCKET, SO_ERROR, &soError, &len)
        return soError == 0
    }
}
