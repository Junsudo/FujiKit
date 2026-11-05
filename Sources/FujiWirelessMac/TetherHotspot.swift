import AppKit
import CoreWLAN
import Darwin
import FujiPTP
import ObjectiveC

/// The network the camera joins, raised by this Mac's own Wi-Fi radio.
///
/// CoreWLAN has a host AP mode, behind methods it does not publish. It needs
/// no internet source, unlike Internet Sharing, and the app picks the name and
/// the password, so both can be shown. The radio gives up its current network
/// while it runs and goes back when the app quits. An access point has no
/// router behind it: the gateway address comes from a root helper, installed
/// once, and addresses come from the DHCP server here, which is also how the
/// camera's address is known the moment it joins.
@MainActor
final class TetherHotspot: ObservableObject {
    enum Status: Equatable {
        case checking
        case ready
        case off
        case starting
        case failed(String)
    }

    @Published private(set) var status: Status = .checking
    @Published private(set) var name: String?
    @Published private(set) var ip: String?
    @Published private(set) var cameraIP: String?
    /// True for this Mac's own network, false when it is on an iPhone's.
    @Published private(set) var isOwn = false
    @Published private(set) var isOpen = false
    let password: String

    private var triedAutomatically = false
    private var dhcp: DHCPServer?
    private let isDemo: Bool

    private static let networkName = "GFX Tether"
    private static let gateway = "192.168.77.1"

    init(demo: (Status, String?, String?)? = nil) {
        isDemo = demo != nil
        let d = UserDefaults.standard
        if let saved = d.string(forKey: "tether.apPassword") {
            password = saved
        } else {
            let letters = Array("abcdefghjkmnpqrstuvwxyz23456789")
            password = String((0..<12).map { _ in letters.randomElement()! })
            d.set(password, forKey: "tether.apPassword")
        }
        if let demo {
            (status, name, ip) = demo
            isOwn = true
            cameraIP = demo.0 == .ready ? "192.168.77.23" : nil
        } else {
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                   object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.shutDown() }
            }
        }
    }

    /// Turns the access point on the first time nothing is up, and keeps the
    /// card honest for as long as it is on screen.
    func watch() async {
        guard !isDemo else { return }
        while !Task.isCancelled {
            refresh()
            if status == .off, !triedAutomatically {
                triedAutomatically = true
                start()
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private func refresh() {
        guard status != .starting else { return }
        if isOwn, status == .ready { return }
        if let wifi = FujiTetherDiscovery.address(of: "en0"), wifi.hasPrefix("172.20.10.") {
            name = CWWiFiClient.shared().interface()?.ssid()
            ip = wifi
            isOwn = false
            status = .ready
        } else if status == .ready || status == .checking {
            name = nil
            ip = nil
            status = .off
        }
    }

    func start() {
        guard status != .starting else { return }
        status = .starting
        Task {
            if !Self.helperIsCurrent {
                let result = await Self.installHelper()
                if result.cancelled {
                    status = .off
                    return
                }
                if let error = result.error {
                    status = .failed(error)
                    return
                }
            }
            switch await Self.startAccessPoint(named: Self.networkName, password: password) {
            case .failure(let failure):
                status = .failed(failure.message)
                return
            case .success(let open):
                isOpen = open
            }
            Self.request("on")
            for _ in 0..<20 where !Self.hasGateway {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            guard Self.hasGateway else {
                Self.stopAccessPoint()
                status = .failed("The access point started but did not get its address.")
                return
            }
            do {
                dhcp = try DHCPServer(gateway: Self.gateway) { [weak self] client in
                    Task { @MainActor in self?.cameraIP = client }
                }
            } catch {
                Self.stopAccessPoint()
                status = .failed(error.localizedDescription)
                return
            }
            name = Self.networkName
            ip = Self.gateway
            isOwn = true
            status = .ready
        }
    }

    func stop() {
        triedAutomatically = true
        shutDown()
        isOwn = false
        name = nil
        ip = nil
        cameraIP = nil
        status = .off
    }

    /// Gives the radio back. Without this the Mac stays off its Wi-Fi network.
    private func shutDown() {
        guard isOwn else { return }
        dhcp?.stop()
        dhcp = nil
        Self.request("off")
        Self.stopAccessPoint()
    }

    /// en0 can keep its old address alongside the alias, so every address
    /// has to be looked at.
    private static var hasGateway: Bool {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return false }
        defer { freeifaddrs(list) }
        var entry = list
        while let e = entry {
            defer { entry = e.pointee.ifa_next }
            guard String(cString: e.pointee.ifa_name) == "en0", let a = e.pointee.ifa_addr,
                  a.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(a, socklen_t(a.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            if String(cString: host) == gateway { return true }
        }
        return false
    }

    // MARK: Host AP

    private struct HostAPFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// True when the network came up without a password.
    private nonisolated static func startAccessPoint(named name: String, password: String) async -> Result<Bool, HostAPFailure> {
        await Task.detached { () -> Result<Bool, HostAPFailure> in
            guard let wifi = CWWiFiClient.shared().interface() else { return .failure(HostAPFailure(message: "This Mac has no Wi-Fi interface.")) }
            let selector = NSSelectorFromString("startHostAPModeWithSSID:securityType:channel:password:error:")
            guard wifi.responds(to: selector) else { return .failure(HostAPFailure(message: "This version of macOS has no host AP mode.")) }
            typealias Start = @convention(c) (AnyObject, Selector, NSData, UInt, CWChannel?, NSString,
                                              AutoreleasingUnsafeMutablePointer<NSError?>?) -> Bool
            let start = unsafeBitCast(wifi.method(for: selector), to: Start.self)
            // 2.4 GHz channel 6 at 20 MHz: every camera can see it.
            let channel = wifi.supportedWLANChannels()?.first {
                $0.channelNumber == 6 && $0.channelBand == .band2GHz && $0.channelWidth == .width20MHz
            }
            // The security argument is an undocumented enum. Measured against
            // airportd: 3 and 4 are refused as an invalid type, 2 is an open
            // network. Higher values are tried first for one with a password,
            // and what actually came up is read back rather than assumed.
            let defaults = UserDefaults.standard
            let known = defaults.object(forKey: "tether.apSecurityMode") as? Int
            var last = "macOS refused host AP mode."
            for security in (known.map { [$0] } ?? []) + Array(5...13) + [2] {
                var error: NSError?
                if start(wifi, selector, Data(name.utf8) as NSData, UInt(security), channel, password as NSString, &error) {
                    defaults.set(security, forKey: "tether.apSecurityMode")
                    return .success(wifi.security() == .none)
                }
                NSLog("host AP security %d refused: %@", security, error?.localizedDescription ?? "no error")
                last = error?.localizedDescription ?? last
                guard error?.domain == NSPOSIXErrorDomain, error?.code == Int(EINVAL) else { break }
            }
            return .failure(HostAPFailure(message: last))
        }.value
    }

    private nonisolated static func stopAccessPoint() {
        CWWiFiClient.shared().interface()?.perform(NSSelectorFromString("stopHostAPMode"))
    }

    // MARK: Helper

    private static let label = "com.fujikit.hotspot"
    private static let daemon = "/Library/LaunchDaemons/\(label).plist"
    private static let tool = "/Library/PrivilegedHelperTools/\(label).sh"
    private static let version = "# fujikit hotspot helper 2"

    private static var helperIsCurrent: Bool {
        FileManager.default.fileExists(atPath: daemon)
            && (try? String(contentsOfFile: tool, encoding: .utf8))?.contains(version) == true
    }

    private static var requestFile: URL {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/FujiWireless", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("hotspot-request")
    }

    private nonisolated static func request(_ word: String) {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/FujiWireless/hotspot-request")
        try? word.write(to: folder, atomically: false, encoding: .utf8)
    }

    /// Runs as root on every change to the request file, and acts on nothing
    /// but the exact words on and off.
    private static var helperScript: String {
        """
        #!/bin/sh
        \(version)
        case "$(cat "$1" 2>/dev/null)" in
        on)  /sbin/ifconfig en0 inet \(gateway) netmask 255.255.255.0 alias ;;
        off) /sbin/ifconfig en0 inet \(gateway) -alias ;;
        esac
        """
    }

    private static var helperJob: Data? {
        try? PropertyListSerialization.data(fromPropertyList: [
            "Label": label,
            "ProgramArguments": ["/bin/sh", tool, requestFile.path],
            "WatchPaths": [requestFile.path],
            "ThrottleInterval": 1,
        ] as [String: Any], format: .xml, options: 0)
    }

    /// Also undoes the earlier helper's edit of Internet Sharing's settings.
    private static func installHelper() async -> (cancelled: Bool, error: String?) {
        let temp = FileManager.default.temporaryDirectory
        let script = temp.appendingPathComponent("\(label).sh")
        let plist = temp.appendingPathComponent("\(label).plist")
        do {
            try helperScript.write(to: script, atomically: true, encoding: .utf8)
            try helperJob?.write(to: plist)
        } catch { return (false, error.localizedDescription) }
        request("off")
        let nat = "/Library/Preferences/SystemConfiguration/com.apple.nat.plist"
        return await asAdministrator("launchctl bootout system/\(label) 2>/dev/null; "
            + "if [ -f \(nat).fujikit ]; then mv \(nat).fujikit \(nat); fi; "
            + "mkdir -p /Library/PrivilegedHelperTools; "
            + "install -o root -g wheel -m 755 '\(script.path)' \(tool); "
            + "install -o root -g wheel -m 644 '\(plist.path)' \(daemon); "
            + "launchctl bootstrap system \(daemon)")
    }

    private nonisolated static func asAdministrator(_ shell: String) async -> (cancelled: Bool, error: String?) {
        await Task.detached {
            let task = Process()
            let errors = Pipe()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            task.arguments = ["-e", "do shell script \"\(shell)\" with administrator privileges"]
            task.standardError = errors
            task.standardOutput = Pipe()
            do {
                try task.run()
                task.waitUntilExit()
            } catch { return (false, error.localizedDescription) }
            let text = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            if text.contains("-128") { return (true, nil) }
            return (false, task.terminationStatus == 0 ? nil : text.trimmingCharacters(in: .whitespacesAndNewlines))
        }.value
    }
}

/// Answers DHCP on en0 for as long as it exists.
private final class DHCPServer: @unchecked Sendable {
    private let socketFD: Int32
    private let lock = NSLock()
    private var running = true

    init(gateway: String, joined: @escaping @Sendable (String) -> Void) throws {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, 4)
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, 4)
        var index = Int32(if_nametoindex("en0"))
        setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, 4)
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(67).bigEndian
        address.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else {
            let code = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        socketFD = fd
        let server = gateway.split(separator: ".").compactMap { UInt8($0) }
        let thread = Thread { [self] in serve(server: server, joined: joined) }
        thread.name = "fuji.tether.dhcp"
        thread.start()
    }

    private var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    func stop() {
        lock.lock(); running = false; lock.unlock()
    }

    private func serve(server: [UInt8], joined: @escaping @Sendable (String) -> Void) {
        var buffer = [UInt8](repeating: 0, count: 1500)
        while isRunning {
            let count = recv(socketFD, &buffer, buffer.count, 0)
            guard count > 0, let reply = FujiDHCP.reply(to: Data(buffer[0..<count]), server: server) else { continue }
            var to = sockaddr_in()
            to.sin_family = sa_family_t(AF_INET)
            to.sin_port = in_port_t(68).bigEndian
            to.sin_addr.s_addr = INADDR_BROADCAST
            _ = reply.data.withUnsafeBytes { bytes in
                withUnsafePointer(to: &to) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(socketFD, bytes.baseAddress, reply.data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            joined(reply.client.map(String.init).joined(separator: "."))
        }
        close(socketFD)
    }
}
