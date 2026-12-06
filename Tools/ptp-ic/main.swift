// Read-only PTP over ImageCaptureCore on the Mac, without the Fuji SDK.
// Lists what the camera offers in whatever CONNECTION MODE it is in, and reads
// every property's descriptor. Writes nothing; never calls SetDevicePropValue.
//
//   swiftc -O Tools/ptp-ic/main.swift -o .build/ptp-ic && .build/ptp-ic [out.tsv]
//
// In USB RAW CONV./BACKUP RESTORE it also decodes 0xD185, the conversion
// profile (fujimod#259 / libfuji d185.c layout: UINT16 word count, UINT8
// length + UTF-16 IOP code, zero padding to 0x201, then one UINT32 each).
import Foundation
import ImageCaptureCore

final class Probe: NSObject, ICDeviceBrowserDelegate, ICCameraDeviceDelegate {
    let browser = ICDeviceBrowser()
    var camera: ICCameraDevice?
    var tid: UInt32 = 1
    let out: String?
    var rows: [String] = []

    init(out: String?) { self.out = out; super.init() }

    func start() {
        browser.delegate = self
        browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue: ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue)!
        browser.start()
        say("browsing")
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { if self.camera == nil { self.say("no camera in 15 s"); exit(1) } }
    }

    func say(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard camera == nil, let cam = device as? ICCameraDevice else { return }
        say("found \(cam.name ?? "?")")
        camera = cam
        cam.delegate = self
        cam.requestOpenSession(options: nil) { err in
            if let err { self.say("open: \(err)"); exit(1) }
            self.say("session open")
            DispatchQueue.global().async { self.run() }
        }
    }
    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {}
    func didRemove(_ device: ICDevice) {}
    func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {}
    func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {}
    func didBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {}
    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}
    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {}

    /// One PTP transaction; returns (response code, data in).
    func ptp(_ op: UInt16, _ params: [UInt32] = []) -> (UInt16, Data) {
        var cmd = Data()
        func u16(_ v: UInt16) { var x = v.littleEndian; cmd.append(Data(bytes: &x, count: 2)) }
        func u32(_ v: UInt32) { var x = v.littleEndian; cmd.append(Data(bytes: &x, count: 4)) }
        u32(UInt32(12 + 4 * params.count)); u16(1); u16(op); u32(tid); params.forEach(u32)
        tid += 1
        let sem = DispatchSemaphore(value: 0)
        var code: UInt16 = 0, data = Data()
        camera!.requestSendPTPCommand(cmd, outData: nil) { d, resp, err in
            data = d
            if resp.count >= 8 { code = resp.subdata(in: 6..<8).withUnsafeBytes { $0.load(as: UInt16.self) } }
            if let err { self.say(String(format: "op 0x%04X: %@", op, "\(err)")) }
            sem.signal()
        }
        if sem.wait(timeout: .now() + 10) == .timedOut { say(String(format: "op 0x%04X timed out", op)) }
        return (code, data)
    }

    struct Reader {
        let d: Data; var i = 0
        init(_ d: Data) { self.d = d }
        var left: Int { d.count - i }
        mutating func u8() -> UInt8 { guard i < d.count else { return 0 }; defer { i += 1 }; return d[d.startIndex + i] }
        mutating func u16() -> UInt16 { UInt16(u8()) | UInt16(u8()) << 8 }
        mutating func u32() -> UInt32 { UInt32(u16()) | UInt32(u16()) << 16 }
        mutating func str() -> String {
            let n = Int(u8()); var u: [UInt16] = []
            for _ in 0..<n { u.append(u16()) }
            return String(decoding: u.prefix { $0 != 0 }, as: UTF16.self)
        }
        mutating func arr16() -> [UInt16] { (0..<Int(u32())).map { _ in u16() } }
    }

    static let size: [UInt16: Int] = [1: 1, 2: 1, 3: 2, 4: 2, 5: 4, 6: 4, 7: 8, 8: 8]

    func value(_ r: inout Reader, _ type: UInt16) -> String {
        if type == 0xFFFF { return "\"\(r.str())\"" }
        switch type {
        case 1: return "\(Int8(bitPattern: r.u8()))"
        case 2: return "\(r.u8())"
        case 3: return "\(Int16(bitPattern: r.u16()))"
        case 4: return String(format: "0x%04X", r.u16())
        case 5: return "\(Int32(bitPattern: r.u32()))"
        case 6: return String(format: "0x%08X", r.u32())
        default:
            if type & 0x4000 != 0 { let n = Int(r.u32()); return "[\(n) items]" + { var t = ""; for _ in 0..<min(n, 4096) { t += " " + value(&r, type & 0x0FFF) }; return t }() }
            return "type 0x\(String(type, radix: 16))"
        }
    }

    /// --watch: GetDeviceInfo once a second, and every byte that changes from
    /// the first read, with its offset. Turn a dial on the body meanwhile.
    func watch(_ first: Data) {
        say("watching DeviceInfo for 60 s: change settings on the body now")
        var last = first
        for t in 1...60 {
            Thread.sleep(forTimeInterval: 1)
            let (c, d) = ptp(0x1001)
            guard c == 0x2001 else { say(String(format: "%2d s: GetDeviceInfo 0x%04X", t, c)); continue }
            if d.count != last.count { say("\(t) s: length \(last.count) -> \(d.count)") }
            let diffs = (0..<min(d.count, last.count)).filter { d[d.startIndex + $0] != last[last.startIndex + $0] }
            if !diffs.isEmpty {
                say("\(t) s: " + diffs.prefix(40).map { String(format: "@%d %02X->%02X", $0, last[last.startIndex + $0], d[d.startIndex + $0]) }.joined(separator: " "))
            }
            last = d
        }
        try? first.write(to: URL(fileURLWithPath: (out ?? "deviceinfo") + ".first.bin"))
        try? last.write(to: URL(fileURLWithPath: (out ?? "deviceinfo") + ".last.bin"))
        camera?.requestCloseSession(options: nil) { _ in exit(0) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { exit(0) }
    }

    func run() {
        let (rc, info) = ptp(0x1001)
        guard rc == 0x2001 else { say(String(format: "GetDeviceInfo 0x%04X", rc)); exit(1) }
        var r = Reader(info)
        _ = r.u16(); _ = r.u32(); _ = r.u16(); let ext = r.str(); let functional = r.u16()
        let ops = r.arr16(), events = r.arr16(), props = r.arr16()
        _ = r.arr16(); _ = r.arr16()
        let maker = r.str(), model = r.str(), version = r.str()
        let serial = r.str()
        say("\(maker) \(model) \(version), ext \"\(ext)\", FunctionalMode 0x\(String(functional, radix: 16)) (libfuji notes 0x02a8 in one mode)")
        // Anything after the standard fields: libfuji's notes say DeviceInfo
        // seems to carry a record of changed properties (a bitmap?).
        say("DeviceInfo \(info.count) bytes, serial \"\(serial)\", \(r.left) bytes after the standard fields")
        if CommandLine.arguments.contains("--watch") { watch(info); return }
        say("operations (\(ops.count)): " + ops.map { String(format: "%04X", $0) }.joined(separator: " "))
        say("events (\(events.count)), properties (\(props.count))")
        rows.append("code\ttype\tget/set\tcurrent\tform")
        for p in props {
            let (c, d) = ptp(0x1014, [UInt32(p)])
            guard c == 0x2001, d.count >= 5 else { rows.append(String(format: "%04X\t\t\trefused 0x%04X\t", p, c)); continue }
            var q = Reader(d)
            _ = q.u16(); let type = q.u16(); let gs = q.u8()
            _ = value(&q, type); let cur = value(&q, type)
            let form = q.u8()
            var formText = ""
            if form == 1 { formText = "range \(value(&q, type))..\(value(&q, type)) step \(value(&q, type))" }
            if form == 2 { let n = Int(q.u16()); formText = "enum " + (0..<n).map { _ in value(&q, type) }.joined(separator: " ") }
            rows.append(String(format: "%04X\t0x%04X\t%@\t%@\t%@", p, type, gs == 1 ? "get/set" : "get", cur, formText))
        }
        say("\(rows.count - 1) descriptors read")
        // The RAW conversion profile, decoded when the camera has it.
        if props.contains(0xD185) {
            let (c, d) = ptp(0x1015, [0xD185])
            if c == 0x2001 {
                var q = Reader(d)
                let words = Int(q.u16()); let iop = q.str()
                q.i = 0x201
                var vals: [UInt32] = []
                while q.left >= 4 && vals.count < words { vals.append(q.u32()) }
                say("D185 profile: \(d.count) bytes, \(words) words, IOP \"\(iop)\"")
                say("  " + vals.enumerated().map { "\($0.offset)=\($0.element)" }.joined(separator: " "))
            } else { say(String(format: "D185 read 0x%04X", c)) }
        }
        let text = rows.joined(separator: "\n") + "\n"
        if let out { try? text.write(toFile: out, atomically: true, encoding: .utf8); say("written to \(out)") } else { print(text, terminator: "") }
        camera?.requestCloseSession(options: nil) { _ in exit(0) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { exit(0) }
    }
}

let probe = Probe(out: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : nil)
probe.start()
RunLoop.main.run()
