import Foundation

/// Reads the system DHCP server's lease file, /var/db/dhcpd_leases.
public enum FujiLeases {
    /// The address leased most recently inside `prefix`, such as "192.168.77.".
    public static func newest(in text: String, prefix: String) -> String? {
        var best: (ip: String, lease: UInt64)?
        for block in text.components(separatedBy: "}") {
            var ip: String?, lease: UInt64 = 0
            for line in block.split(separator: "\n") {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("ip_address=") { ip = String(t.dropFirst(11)) }
                if t.hasPrefix("lease=0x") { lease = UInt64(t.dropFirst(8), radix: 16) ?? 0 }
            }
            if let ip, ip.hasPrefix(prefix), lease >= (best?.lease ?? 0) { best = (ip, lease) }
        }
        return best?.ip
    }
}
