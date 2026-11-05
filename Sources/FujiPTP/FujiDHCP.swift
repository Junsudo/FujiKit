import Foundation

/// The little DHCP this app needs: the Mac's own access point has no router
/// behind it, and a camera on it gets its address from nobody else.
public enum FujiDHCP {
    /// A parsed request, or nil for anything that is not one we answer.
    public static func reply(to packet: Data, server: [UInt8]) -> (data: Data, client: [UInt8])? {
        let p = [UInt8](packet)
        guard p.count >= 240, p[0] == 1, p[1] == 1, p[2] == 6,
              Array(p[236..<240]) == magic, let kind = messageType(p) else { return nil }
        let answer: UInt8
        switch kind {
        case 1: answer = 2      // DISCOVER → OFFER
        case 3: answer = 5      // REQUEST → ACK
        default: return nil
        }
        let client = address(forMAC: Array(p[28..<34]), server: server)
        var r = [UInt8](repeating: 0, count: 236)
        r[0] = 2; r[1] = 1; r[2] = 6
        r.replaceSubrange(4..<8, with: p[4..<8])            // xid
        r.replaceSubrange(10..<12, with: p[10..<12])        // flags
        r.replaceSubrange(16..<20, with: client)            // yiaddr
        r.replaceSubrange(20..<24, with: server)            // siaddr
        r.replaceSubrange(28..<44, with: p[28..<44])        // chaddr
        r += magic
        r += [53, 1, answer]
        r += [54, 4] + server
        r += [51, 4, 0, 1, 0x51, 0x80]                      // one day
        r += [1, 4, 255, 255, 255, 0]
        r += [3, 4] + server
        r.append(255)
        if r.count < 300 { r += [UInt8](repeating: 0, count: 300 - r.count) }
        return (Data(r), client)
    }

    /// One steady address per camera, .10 to .49.
    public static func address(forMAC mac: [UInt8], server: [UInt8]) -> [UInt8] {
        Array(server[0..<3]) + [UInt8(10 + mac.reduce(0) { $0 + Int($1) } % 40)]
    }

    private static let magic: [UInt8] = [0x63, 0x82, 0x53, 0x63]

    private static func messageType(_ p: [UInt8]) -> UInt8? {
        var i = 240
        while i + 1 < p.count, p[i] != 255 {
            if p[i] == 0 { i += 1; continue }
            let length = Int(p[i + 1])
            if p[i] == 53, length == 1, i + 2 < p.count { return p[i + 2] }
            i += 2 + length
        }
        return nil
    }
}
