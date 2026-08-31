import Foundation
import Network

/// Fujifilm's wireless handshake, which has to happen before PTP/IP will work.
///
/// Joining the camera's access point is not enough. The camera broadcasts for a
/// client and waits to be answered; with no answer it decides no app is present
/// — the body literally shows "please ensure that FUJIFILM digital app is
/// installed in smartphone" — and takes the access point down again.
///
/// The exchange, reproduced from libfuji's discovery.c:
///   1. We listen on three UDP ports and one TCP tether port.
///   2. The camera sends a datagram naming the client it expects and its own
///      address, e.g. `DISCOVER <name>` / `DSCADDR <ip>` / `DSCMODEL <model>`.
///   3. We connect back to its notify port and send an HTTP NOTIFY carrying
///      that same name — the camera is looking for a specific importer, so we
///      echo whatever it asked for rather than inventing one.
///   4. We run a short HTTP server on the register/connect port for the camera
///      to call, and answer 200 OK.
///   5. Only then does the camera accept a PTP/IP connection on 55740.
public final class FujiWiFiDiscovery {

    /// Ports Fujifilm uses for the wireless handshake.
    public enum Port {
        /// Camera announces itself here; we answer on `notify`.
        public static let autosaveRegister: UInt16 = 51542
        public static let autosaveConnect: UInt16 = 51541
        /// Where the client sends its HTTP NOTIFY.
        public static let autosaveNotify: UInt16 = 51540
        /// Wireless tethered shooting announces here instead.
        public static let tether: UInt16 = 51560
        public static let pcssBroadcast: UInt16 = 51562
        /// PTP/IP itself, once the handshake has completed.
        public static let ptpCommand: UInt16 = 55740
        public static let ptpEvent: UInt16 = 55741
        public static let ptpLiveView: UInt16 = 55742
    }

    /// What the camera told us about itself.
    public struct CameraAnnouncement: Sendable {
        /// The importer name the camera is looking for. Echo it back verbatim.
        public var clientName: String = ""
        public var cameraIP: String = ""
        public var cameraModel: String = ""
        /// Which port the announcement arrived on, which decides what comes next.
        public var arrivedOn: UInt16 = 0
    }

    public var onLog: ((String) -> Void)?
    private func log(_ message: String) { onLog?(message) }

    private var listeners: [NWListener] = []
    private let queue = DispatchQueue(label: "dev.junsu.fujikit.discovery")
    private let lock = NSLock()
    private var announcement: CameraAnnouncement?
    private var waiter: CheckedContinuation<CameraAnnouncement, Error>?

    public init() {}

    /// Listens until the camera announces itself, then answers.
    ///
    /// Returns what the camera said, including the address to open PTP/IP on.
    public func waitForCamera(timeout: TimeInterval = 60) async throws -> CameraAnnouncement {
        try startListening()
        defer { stop() }

        let found = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<CameraAnnouncement, Error>) in
            lock.lock(); waiter = cont; lock.unlock()
            queue.asyncAfter(deadline: .now() + timeout) {
                self.lock.lock()
                let pending = self.waiter
                self.waiter = nil
                self.lock.unlock()
                pending?.resume(throwing: FujiPTPError.timeout(
                    "camera never announced itself — is the phone/Mac on the camera's WiFi?"))
            }
        }

        // Answering is what stops the camera concluding no app is present.
        if found.arrivedOn == Port.autosaveRegister || found.arrivedOn == Port.autosaveConnect {
            try await sendNotify(to: found)
        }
        return found
    }

    private func startListening() throws {
        for port in [Port.autosaveRegister, Port.autosaveConnect, Port.pcssBroadcast] {
            try startUDP(port: port)
        }
        log("listening on \(Port.autosaveRegister), \(Port.autosaveConnect), \(Port.pcssBroadcast)")
    }

    private func startUDP(port: UInt16) throws {
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let listener = try NWListener(using: params, on: nwPort)
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: self?.queue ?? .main)
            connection.receiveMessage { data, _, _, _ in
                guard let self, let data, !data.isEmpty else { return }
                let text = String(decoding: data, as: UTF8.self)
                self.log("[\(port)] \(text.replacingOccurrences(of: "\r\n", with: " | "))")
                self.handleGreeting(text, port: port)
            }
        }
        listener.start(queue: queue)
        listeners.append(listener)
    }

    /// Parses `DISCOVER <name>`, `DSCADDR <ip>`, `DSCMODEL <model>` out of the
    /// camera's datagram. Fields are whitespace/colon separated.
    private func handleGreeting(_ text: String, port: UInt16) {
        var found = CameraAnnouncement()
        found.arrivedOn = port
        let tokens = text.split(whereSeparator: { " :\r\n".contains($0) }).map(String.init)
        var index = 0
        while index < tokens.count {
            let key = tokens[index]
            let value = index + 1 < tokens.count ? tokens[index + 1] : ""
            switch key {
            case "DISCOVER": found.clientName = value; index += 2
            case "DSCADDR": found.cameraIP = value; index += 2
            case "DSCMODEL": found.cameraModel = value; index += 2
            default: index += 1
            }
        }
        guard !found.cameraIP.isEmpty || !found.clientName.isEmpty else { return }

        lock.lock()
        announcement = found
        let pending = waiter
        waiter = nil
        lock.unlock()
        pending?.resume(returning: found)
    }

    /// Sends the HTTP NOTIFY that identifies us as the importer the camera asked
    /// for. Plain BSD sockets: this is one short request/response and does not
    /// justify a Network.framework connection dance.
    private func sendNotify(to found: CameraAnnouncement) async throws {
        guard !found.cameraIP.isEmpty else { return }
        let body = """
        NOTIFY * HTTP/1.1\r
        HOST: \(found.cameraIP):\(Port.autosaveNotify)\r
        IMPORTER: \(found.clientName)\r
        \r

        """
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw FujiPTPError.notConnected }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = Port.autosaveNotify.bigEndian
        inet_pton(AF_INET, found.cameraIP, &addr.sin_addr)

        let connected = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            throw FujiPTPError.timeout("could not reach the camera's notify port")
        }
        _ = body.withCString { send(fd, $0, strlen($0), 0) }

        var buffer = [UInt8](repeating: 0, count: 512)
        let received = recv(fd, &buffer, buffer.count, 0)
        if received > 0 {
            let reply = String(decoding: buffer[0..<received], as: UTF8.self)
            log("notify reply: \(reply.replacingOccurrences(of: "\r\n", with: " | "))")
        }
        log("announced as importer \"\(found.clientName)\"")
    }

    public func stop() {
        listeners.forEach { $0.cancel() }
        listeners.removeAll()
    }
}
