import Foundation

/// The handshake that starts wireless tethered shooting, where the camera has
/// joined a network rather than raised one of its own.
///
/// The roles are the other way round from every other Fuji connection: the
/// computer listens and the camera dials in. That is why a camera sitting in
/// `WIRELESS TETHER SHOOTING FIXED` has no open ports and answers nothing —
/// it is waiting to be invited.
///
/// The sequence, from libfuji's `discovery.c`:
///
///   1. Listen on TCP 51560.
///   2. Broadcast a PCSS datagram to the subnet on UDP 51562.
///   3. The camera connects to 51560 and announces its address, model and the
///      port it wants to be reached on.
///   4. Answer `HTTP/1.1 200 OK` and hang up.
///   5. Connect back to the camera on the port it named and speak Fuji PTP.
///
/// libfuji sends the broadcast to a hardcoded 192.168.1.255, which only reaches
/// cameras on that one subnet. The address is derived here instead.
public final class FujiTetherDiscovery {

    public struct Camera {
        public let address: String
        public let model: String
        public let port: UInt16
    }

    public enum Failure: LocalizedError {
        case noLocalAddress(String)
        case socketFailed(String)
        case timedOut

        public var errorDescription: String? {
            switch self {
            case .noLocalAddress(let interface):
                return "no IPv4 address on \(interface) — is it on the camera's network?"
            case .socketFailed(let what):
                return what
            case .timedOut:
                return "the camera never called back"
            }
        }
    }

    public var onLog: ((String) -> Void)?
    private func log(_ message: String) { onLog?(message) }

    public init() {}

    /// Puts up the invitation and waits for the camera to take it.
    public func waitForCamera(interface: String = "en0",
                              timeout: TimeInterval = 60) throws -> Camera {
        guard let local = Self.address(of: interface) else {
            throw Failure.noLocalAddress(interface)
        }
        log("listening on \(local):51560, inviting on \(Self.broadcast(for: local)):51562")

        let server = try openServer(on: local)
        defer { Darwin.close(server) }
        let announcer = try openBroadcaster()
        defer { Darwin.close(announcer) }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            // The camera only looks for an invitation now and then, so this
            // repeats rather than being sent once.
            try? announce(on: announcer, from: local)

            var readable = fd_set()
            fdZero(&readable)
            fdSet(server, &readable)
            var wait = timeval(tv_sec: 2, tv_usec: 0)
            let ready = select(server + 1, &readable, nil, nil, &wait)
            guard ready > 0 else { continue }

            var address = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(server, $0, &length)
                }
            }
            guard client >= 0 else { continue }
            defer { Darwin.close(client) }

            var buffer = [UInt8](repeating: 0, count: 1024)
            let read = recv(client, &buffer, buffer.count - 1, 0)
            guard read > 0 else { continue }
            let greeting = String(decoding: buffer[0..<read], as: UTF8.self)
            log("camera called: \(greeting.replacingOccurrences(of: "\r\n", with: " "))")

            let reply = "HTTP/1.1 200 OK\r\n"
            _ = reply.withCString { send(client, $0, strlen($0) + 1, 0) }

            if let camera = Self.parse(greeting) { return camera }
        }
        throw Failure.timedOut
    }

    // MARK: - Sockets

    private func openServer(on local: String) throws -> Int32 {
        let handle = socket(AF_INET, SOCK_STREAM, 0)
        guard handle >= 0 else { throw Failure.socketFailed("could not open a socket") }
        var yes: Int32 = 1
        setsockopt(handle, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(51560).bigEndian
        address.sin_addr.s_addr = inet_addr(local)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(handle, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            Darwin.close(handle)
            throw Failure.socketFailed("could not listen on \(local):51560 — \(String(cString: strerror(errno)))")
        }
        guard listen(handle, 5) == 0 else {
            Darwin.close(handle)
            throw Failure.socketFailed("listen failed")
        }
        return handle
    }

    private func openBroadcaster() throws -> Int32 {
        let handle = socket(AF_INET, SOCK_DGRAM, 0)
        guard handle >= 0 else { throw Failure.socketFailed("could not open a datagram socket") }
        var yes: Int32 = 1
        setsockopt(handle, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        return handle
    }

    private func announce(on handle: Int32, from local: String) throws {
        let message = "DISCOVERY * HTTP/1.1\r\nHOST: \(local)\r\nMX: 5\r\nSERVICE: PCSS/1.0\r\n"
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(51562).bigEndian
        address.sin_addr.s_addr = inet_addr(Self.broadcast(for: local))
        let sent = message.withCString { text in
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(handle, text, strlen(text), 0, $0,
                           socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        if sent < 0 { throw Failure.socketFailed("broadcast refused") }
    }

    // MARK: - Reading the camera's greeting

    /// The camera announces itself in an SSDP-ish block naming its address, its
    /// model, and the port it expects to be called back on.
    static func parse(_ greeting: String) -> Camera? {
        var address = "", model = "", port: UInt16 = 55740
        let fields = greeting.split(whereSeparator: { " :\r\n".contains($0) }).map(String.init)
        var index = 0
        while index < fields.count - 1 {
            switch fields[index] {
            case "DSC": address = fields[index + 1]
            case "CAMERANAME": model = fields[index + 1]
            case "DSCPORT": port = UInt16(fields[index + 1]) ?? port
            default: break
            }
            index += 1
        }
        guard !address.isEmpty else { return nil }
        return Camera(address: address, model: model, port: port)
    }

    // MARK: - Addresses

    /// The IPv4 address of one interface, or nil when it has none.
    public static func address(of interface: String) -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            let item = entry.pointee
            if String(cString: item.ifa_name) == interface,
               item.ifa_addr?.pointee.sa_family == sa_family_t(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(item.ifa_addr, socklen_t(item.ifa_addr.pointee.sa_len),
                               &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    return String(cString: host)
                }
            }
            cursor = item.ifa_next
        }
        return nil
    }

    /// The subnet's broadcast address, assuming the /24 these cameras use.
    static func broadcast(for local: String) -> String {
        var parts = local.split(separator: ".").map(String.init)
        guard parts.count == 4 else { return "255.255.255.255" }
        parts[3] = "255"
        return parts.joined(separator: ".")
    }
}

// fd_set is opaque in Swift, so the two macros have to be written out.
private func fdZero(_ set: inout fd_set) {
    withUnsafeMutableBytes(of: &set) { $0.initializeMemory(as: UInt8.self, repeating: 0) }
}

private func fdSet(_ handle: Int32, _ set: inout fd_set) {
    let index = Int(handle) / 32
    let bit = Int32(handle) % 32
    withUnsafeMutablePointer(to: &set.fds_bits) {
        $0.withMemoryRebound(to: Int32.self, capacity: 32) {
            $0[index] |= Int32(1 << bit)
        }
    }
}
