import AppKit
import CoreWLAN
import Darwin
import FujiPTP
import ObjectiveC

/// The network the camera joins, raised by this Mac's own Wi-Fi radio.
///
/// CoreWLAN has a host AP mode, behind methods it does not publish. It needs
/// no internet source, unlike Internet Sharing, and the app picks the name. The
/// network is open, so nothing has to be typed on the camera. The radio gives up its current network
/// while it runs and goes back when the app quits. An access point has no
/// router behind it, so a root helper, installed once, gives the gateway address
/// to ap1, the interface macOS raises for host AP mode (en0 goes inactive), and runs the system's own DHCP server on it. Its lease file is how
/// the app learns that the camera has joined.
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
    /// Counts leases, so a camera rejoining with the same address still shows.
    @Published private(set) var joinEvents = 0
    /// True for this Mac's own network, false when it is on an iPhone's.
    @Published private(set) var isOwn = false
    private var triedAutomatically = false
    private var retried = false
    private var prefers5GHz = true
    private var on5GHz = false
    private var readySince: Date?
    private var leasesSeen: Date?
    private var beacon: DiscoveryBeacon?
    let isDemo: Bool

    private static let networkName = "GFX Tether"
    private static let gateway = "192.168.77.1"

    init(demo: (Status, String?, String?)? = nil) {
        isDemo = demo != nil
        if let demo {
            (status, name, ip) = demo
            isOwn = true
        } else {
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                   object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.shutDown() }
            }
        }
    }

    func demoCameraJoined(_ address: String) { cameraIP = address }

    /// Turns the access point on the first time nothing is up, and keeps the
    /// card honest for as long as it is on screen.
    func watch() async {
        guard !isDemo else { return }
        while !Task.isCancelled {
            refresh()
            readLeases()
            if status == .off, !triedAutomatically {
                triedAutomatically = true
                start()
            }
            if case .failed = status, !retried {
                retried = true
                start()
            }
            // A camera that never turned up may simply not reach 5 GHz. Long
            // enough that someone typing on the camera is not thrown off.
            if status == .ready, isOwn, on5GHz, cameraIP == nil, let since = readySince,
               Date().timeIntervalSince(since) > 180 {
                prefers5GHz = false
                shutDown()
                isOwn = false
                status = .off
                start()
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private func readLeases() {
        guard isOwn, status == .ready, let since = readySince else { return }
        let path = "/var/db/dhcpd_leases"
        guard let changed = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
              changed >= since, changed != leasesSeen,
              let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        leasesSeen = changed
        if let address = FujiLeases.newest(in: text, prefix: "192.168.77.") {
            cameraIP = address
            joinEvents += 1
        }
    }

    private func refresh() {
        guard status != .starting else { return }
        if isOwn, status == .ready { return }
        if let wifi = FujiNetwork.addresses(of: "en0").first(where: { $0.hasPrefix("172.20.10.") }) {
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
            switch await Self.startAccessPoint(named: Self.networkName, prefer5GHz: prefers5GHz) {
            case .failure(let failure):
                status = .failed(failure.message)
                return
            case .success(let started):
                on5GHz = started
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
            beacon = DiscoveryBeacon(host: Self.gateway)
            name = Self.networkName
            ip = Self.gateway
            isOwn = true
            readySince = Date()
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
        beacon?.stop()
        beacon = nil
        Self.request("off")
        Self.stopAccessPoint()
    }

    private static var hasGateway: Bool { FujiNetwork.addresses(of: "ap1").contains(gateway) }

    // MARK: Host AP

    private struct HostAPFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// 5 GHz first, for transfer speed, then 2.4 GHz, which every camera sees.
    private nonisolated static func startAccessPoint(named name: String, prefer5GHz: Bool) async -> Result<Bool, HostAPFailure> {
        await Task.detached { () -> Result<Bool, HostAPFailure> in
            guard let wifi = CWWiFiClient.shared().interface() else { return .failure(HostAPFailure(message: "This Mac has no Wi-Fi interface.")) }
            let selector = NSSelectorFromString("startHostAPModeWithSSID:securityType:channel:password:error:")
            guard wifi.responds(to: selector) else { return .failure(HostAPFailure(message: "This version of macOS has no host AP mode.")) }
            typealias Start = @convention(c) (AnyObject, Selector, NSData, UInt, CWChannel?, NSString,
                                              AutoreleasingUnsafeMutablePointer<NSError?>?) -> Bool
            let start = unsafeBitCast(wifi.method(for: selector), to: Start.self)
            let channels = wifi.supportedWLANChannels() ?? []
            func channel(_ number: Int, _ band: CWChannelBand) -> CWChannel? {
                channels.filter { $0.channelNumber == number && $0.channelBand == band }
                    .max { $0.channelWidth.rawValue < $1.channelWidth.rawValue }
            }
            let order = (prefer5GHz ? [channel(36, .band5GHz)] : []) + [channel(6, .band2GHz)]
            // The security argument is an undocumented enum; 2 is an open
            // network, measured against airportd. Nothing is typed on the camera.
            var last = "macOS refused host AP mode."
            for candidate in order.compactMap({ $0 }) {
                var error: NSError?
                if start(wifi, selector, Data(name.utf8) as NSData, 2, candidate, "" as NSString, &error) {
                    NSLog("host AP up: ch%d", candidate.channelNumber)
                    return .success(candidate.channelBand == .band5GHz)
                }
                NSLog("host AP ch%d refused: %@", candidate.channelNumber, error?.localizedDescription ?? "no error")
                last = error?.localizedDescription ?? last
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
    private static let version = "# fujikit hotspot helper 6"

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
        C=/etc/bootpd.plist
        D=/var/tmp/fujikit
        case "$(cat "$1" 2>/dev/null)" in
        on)
          /sbin/ifconfig ap1 inet \(gateway) netmask 255.255.255.0 up
          [ -f "$C.fujikit" ] || cp "$C" "$C.fujikit"
          cat > "$C" <<'PLIST'
        \(dhcpConfig)
        PLIST
          /bin/mkdir -p "$D"
          { /bin/date; /sbin/ifconfig ap1; /sbin/ifconfig en0; /usr/sbin/netstat -rn -f inet; } > "$D/net.txt" 2>&1
          /usr/bin/pkill -f "tcpdump.*fujikit" ; /usr/bin/pkill -x bootpd
          /usr/sbin/tcpdump -i ap1 -n -U -Z root -w "$D/ap1.pcap" > "$D/tcpdump.log" 2>&1 &
          /usr/libexec/bootpd -d -v > "$D/bootpd.log" 2>&1 &
          ;;
        off)
          /usr/bin/pkill -x bootpd
          /usr/bin/pkill -f "tcpdump.*fujikit"
          [ -f "$C.fujikit" ] && mv "$C.fujikit" "$C"
          /sbin/ifconfig ap1 inet \(gateway) -alias
          /bin/chmod -R a+rX "$D"
          ;;
        esac
        """
    }

    private static let dhcpConfig = """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict>
        <key>bootp_enabled</key><false/>
        <key>detect_other_dhcp_server</key><false/>
        <key>dhcp_enabled</key><array><string>ap1</string></array>
        <key>ignore_allow_deny</key><array><string>ap1</string></array>
        <key>reply_threshold_seconds</key><integer>0</integer>
        <key>Subnets</key><array><dict>
        <key>name</key><string>GFX Tether</string>
        <key>net_address</key><string>192.168.77.0</string>
        <key>net_mask</key><string>255.255.255.0</string>
        <key>net_range</key><array><string>192.168.77.10</string><string>192.168.77.49</string></array>
        <key>allocate</key><true/>
        <key>lease_max</key><integer>86400</integer>
        <key>dhcp_router</key><string>\(gateway)</string>
        </dict></array>
        </dict></plist>
        """

    private static var helperJob: Data? {
        try? PropertyListSerialization.data(fromPropertyList: [
            "Label": label,
            "ProgramArguments": ["/bin/sh", tool, requestFile.path],
            "WatchPaths": [requestFile.path],
            "ThrottleInterval": 1,
            // tcpdump and bootpd outlive the script that starts them.
            "AbandonProcessGroup": true,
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

/// Tells a waiting camera that tethering software is here. The SDK sends this
/// itself but never on ap1, which it does not treat as a network; its listener
/// on TCP 51560 takes the camera's call all the same, so only the broadcast
/// has to be supplied.
private final class DiscoveryBeacon: @unchecked Sendable {
    private let lock = NSLock()
    private var running = true

    init(host: String) {
        let message = Array("DISCOVERY * HTTP/1.1\r\nHOST: \(host)\r\nMX: 5\r\nSERVICE: PCSS/1.0\r\n".utf8) + [0]
        let parts = host.split(separator: ".").map(String.init)
        let broadcast = (parts.prefix(3) + ["255"]).joined(separator: ".")
        let thread = Thread { [self] in send(message, to: broadcast) }
        thread.name = "fuji.tether.beacon"
        thread.start()
    }

    func stop() {
        lock.lock(); running = false; lock.unlock()
    }

    private var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    private func send(_ message: [UInt8], to broadcast: String) {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, 4)
        var index = Int32(if_nametoindex("ap1"))
        setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, 4)
        var to = sockaddr_in()
        to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        to.sin_family = sa_family_t(AF_INET)
        to.sin_port = in_port_t(51562).bigEndian
        to.sin_addr.s_addr = inet_addr(broadcast)
        while isRunning {
            let sent = withUnsafePointer(to: &to) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, message, message.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if sent < 0 { NSLog("discovery beacon failed: %s", strerror(errno)) }
            Thread.sleep(forTimeInterval: 2)
        }
    }
}
