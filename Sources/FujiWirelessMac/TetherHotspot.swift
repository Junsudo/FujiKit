import AppKit
import CoreWLAN
import FujiPTP

/// The network the camera joins, raised by this Mac when nothing else is up.
///
/// macOS has no API for Internet Sharing. The switch is its configuration file
/// plus a launchd job, both root-owned. So the first start installs a small
/// root helper, behind one administrator prompt, and from then on the app
/// flips sharing by writing a request file the helper watches: no prompt, and
/// nothing to click in System Settings. The Wi-Fi password lives in the system
/// keychain out of reach, so the user types it here once and it is shown back
/// in the instructions.
@MainActor
final class TetherHotspot: ObservableObject {
    enum Status: Equatable {
        case checking
        /// A shared network is up.
        case ready
        case off
        case starting
        case failed(String)
    }

    @Published private(set) var status: Status = .checking
    @Published private(set) var name: String?
    @Published private(set) var ip: String?
    /// True for this Mac's own hotspot, false when it is on an iPhone's.
    @Published private(set) var isOwn = false
    @Published var password: String {
        didSet { UserDefaults.standard.set(password, forKey: "tether.hotspotPassword") }
    }

    private var triedAutomatically = false
    private let isDemo: Bool

    private static let config = "/Library/Preferences/SystemConfiguration/com.apple.nat.plist"
    private static let job = "/System/Library/LaunchDaemons/com.apple.InternetSharing.plist"

    init(demo: (Status, String?, String?)? = nil) {
        password = UserDefaults.standard.string(forKey: "tether.hotspotPassword") ?? ""
        isDemo = demo != nil
        if let demo {
            (status, name, ip) = demo
            isOwn = true
            password = "fuji-tether"
        }
    }

    /// Keeps the card honest for as long as it is on screen, and turns the
    /// hotspot on the first time it finds nothing up.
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
        if let bridge = FujiTetherDiscovery.address(of: "bridge100") {
            name = Self.ownName()
            ip = bridge
            isOwn = true
            status = .ready
        } else if let wifi = FujiTetherDiscovery.address(of: "en0"), wifi.hasPrefix("172.20.10.") {
            name = CWWiFiClient.shared().interface()?.ssid()
            ip = wifi
            isOwn = false
            status = .ready
        } else if status == .ready || status == .checking {
            name = nil
            ip = nil
            isOwn = false
            status = .off
        }
    }

    private static func ownName() -> String? {
        let plist = NSDictionary(contentsOfFile: config)
        let nat = plist?["NAT"] as? [String: Any]
        let airport = nat?["AirPort"] as? [String: Any]
        return airport?["NetworkName"] as? String
    }

    func start() {
        guard status != .starting else { return }
        status = .starting
        Task {
            var failure: String?
            if !FileManager.default.fileExists(atPath: Self.daemon) {
                let result = await Self.installHelper()
                if result.cancelled {
                    status = .off
                    return
                }
                failure = result.error
            }
            Self.request("on")
            for _ in 0..<15 {
                if FujiTetherDiscovery.address(of: "bridge100") != nil {
                    status = .checking
                    refresh()
                    return
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            status = .failed(failure ?? "macOS did not start sharing.")
        }
    }

    func stop() {
        Self.request("off")
        triedAutomatically = true
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            status = .checking
            refresh()
        }
    }

    func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Sharing-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Helper

    private static let label = "com.fujikit.hotspot"
    private static let daemon = "/Library/LaunchDaemons/\(label).plist"
    private static let tool = "/Library/PrivilegedHelperTools/\(label).sh"

    private static var requestFile: URL {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/FujiWireless", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("hotspot-request")
    }

    private static func request(_ word: String) {
        try? word.write(to: requestFile, atomically: false, encoding: .utf8)
    }

    /// Runs as root on every change to the request file, and acts on nothing
    /// but the exact words on and off.
    private static var helperScript: String {
        """
        #!/bin/sh
        P=\(config)
        B=/usr/libexec/PlistBuddy
        J=\(job)
        case "$(cat "$1" 2>/dev/null)" in
        on)
          [ -f "$P.fujikit" ] || cp "$P" "$P.fujikit"
          $B -c 'Set :NAT:Enabled 1' "$P"
          $B -c 'Set :NAT:AirPort:Enabled 1' "$P"
          $B -c 'Delete :NAT:SharingDevices' "$P"
          $B -c 'Add :NAT:SharingDevices array' "$P"
          $B -c 'Add :NAT:SharingDevices:0 string en0' "$P"
          launchctl load -w "$J"
          ;;
        off)
          launchctl unload -w "$J"
          ;;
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

    private static func installHelper() async -> (cancelled: Bool, error: String?) {
        let temp = FileManager.default.temporaryDirectory
        let script = temp.appendingPathComponent("\(label).sh")
        let plist = temp.appendingPathComponent("\(label).plist")
        do {
            try helperScript.write(to: script, atomically: true, encoding: .utf8)
            try helperJob?.write(to: plist)
        } catch { return (false, error.localizedDescription) }
        request("off")
        return await asAdministrator("mkdir -p /Library/PrivilegedHelperTools; "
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
