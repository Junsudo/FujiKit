// Checks that need no camera. Every check prints PASS / FAIL.

import Foundation
import FujiPTP
import CFujiXSDK

var failures = 0
func check(_ name: String, _ actual: String, _ expected: String) {
    if actual == expected {
        print("PASS: \(name) → \(actual)")
    } else {
        print("FAIL: \(name) → got '\(actual)', expected '\(expected)'")
        failures += 1
    }
}
func check<T: Equatable>(_ name: String, _ actual: T, _ expected: T) {
    if actual == expected {
        print("PASS: \(name) → \(actual)")
    } else {
        print("FAIL: \(name) → got '\(actual)', expected '\(expected)'")
        failures += 1
    }
}

// ====== Tap on the picture to focus area ======
check("tap centre is the middle cell", FujiHelpers.tapToFujiGrid(xf: 0.5, yf: 0.5) == (0, 0), true)
check("tap top left", FujiHelpers.tapToFujiGrid(xf: 0, yf: 0) == (-3, 3), true)
check("tap bottom right", FujiHelpers.tapToFujiGrid(xf: 1, yf: 1) == (3, -3), true)


// ====== Labels and layouts for the wider control set ======
check("liveview zoom ladder is out of order in the SDK", XSDKValues.liveZoomLabel(4), "×4")
check("liveview zoom with a fraction", XSDKValues.liveZoomLabel(10), "×13.1")
check("liveview zoom code 0x11", XSDKValues.liveZoomLabel(0x11), "×12")
check("AF mode single point", XSDKValues.afModeLabel(0x8001), "Single point")
check("self timer in seconds", XSDKValues.captureDelayLabel(10000), "10 s")
check("self timer off", XSDKValues.captureDelayLabel(0), "Off")
check("image size L 4:3", XSDKValues.imageSizeLabel(14), "L 4:3")
check("card fine has no problem text", XSDKValues.mediaProblem(1) == nil, true)
check("card missing", XSDKValues.mediaProblem(3), "No card")
check("MF assist peaking", XSDKValues.mfAssistLabel(6), "Peaking red low")
check("MF assist meter with peaking", XSDKValues.mfAssistLabel(0x1005), "Meter + peak white high")
check("auto power off disabled", XSDKValues.autoPowerOffLabel(3), "Off")
check("focus limiter range", XSDKValues.focusLimiterLabel(3), "Range 2")
check("signed shift", XSDKValues.signedLabel(4), "+4")
check("focus cap is eight longs", MemoryLayout<FXFocusPosCap>.size, 64)
check("face frame is fourteen longs", MemoryLayout<FXFaceFrame>.size, 112)


// ====== Discovery messages on the Mac's own network ======
let beaconText = String(decoding: FujiDiscoveryMessage.beacon(host: "192.168.77.1"), as: UTF8.self)
check("beacon matches what the SDK sends", beaconText, "DISCOVERY * HTTP/1.1\r\nHOST: 192.168.77.1\r\nMX: 5\r\nSERVICE: PCSS/1.0\r\n\u{0}")
let cameraCall = Data("NOTIFY 192.168.77.1 HTTP/1.1\r\nDSC: 192.168.77.10\r\nHOST: 192.168.77.1\r\n".utf8)
check("the call is retargeted, the camera's own address kept",
      String(decoding: FujiDiscoveryMessage.retarget(cameraCall, from: "192.168.77.1", to: "192.168.78.1"), as: UTF8.self),
      "NOTIFY 192.168.78.1 HTTP/1.1\r\nDSC: 192.168.77.10\r\nHOST: 192.168.78.1\r\n")


// ====== Earlier shots in the save folder ======
let shotNames = ["GFX_20261105_120000.RAF", "GFX_20261105_120000.JPG", "GFX_20261105_120000-1.JPG",
                 "GFX_20261104_090000.JPG", "notes.txt", ".DS_Store", "IMG_1.JPG"]
let shotGroups = FujiShotFiles.group(shotNames)
check("shots newest first, one group per release", shotGroups.map { $0.first ?? "" },
      ["GFX_20261105_120000-1.JPG", "GFX_20261105_120000.JPG", "GFX_20261104_090000.JPG"])
check("JPEG is first in a RAW + JPEG pair", shotGroups[1], ["GFX_20261105_120000.JPG", "GFX_20261105_120000.RAF"])


// ====== System DHCP lease file ======
let leases = """
{
	name=old
	ip_address=192.168.64.2
	hw_address=1,ee:fa:30:c3:0:d1
	lease=0x7fffffff
}
{
	name=GFX100RF
	ip_address=192.168.77.11
	hw_address=1,10:e1:8e:a0:81:a
	lease=0x6abd7be7
}
{
	name=GFX100RF
	ip_address=192.168.77.12
	hw_address=1,10:e1:8e:a0:81:b
	lease=0x6abd7be8
}
"""
check("newest lease in our subnet", FujiLeases.newest(in: leases, prefix: "192.168.77."), "192.168.77.12")
check("no lease in another subnet", FujiLeases.newest(in: leases, prefix: "10.0.0.") == nil, true)


// ====== FUJIFILM SDK bridge: value labels and struct layout (WT-01) ======
// The SDK encodes exposure its own way (shutter in µs on a power-of-two
// ladder, ISO negative for AUTO, F × 100, EV in tenths of a third). The C
// bridge re-declares two pack(1) structures; their sizes must match the SDK.
check("xsdk shutter 1\"", XSDKValues.shutterLabel(1000000), "1\"")
check("xsdk shutter 30\"", XSDKValues.shutterLabel(32000000), "30\"")
check("xsdk shutter 1/60", XSDKValues.shutterLabel(15625), "1/60")
check("xsdk shutter 1/250", XSDKValues.shutterLabel(3906), "1/250")
check("xsdk shutter 1/4000", XSDKValues.shutterLabel(244), "1/4000")
check("xsdk shutter 1/8000", XSDKValues.shutterLabel(122), "1/8000")
check("xsdk shutter BULB", XSDKValues.shutterLabel(-1), "BULB")
check("xsdk EV +1", XSDKValues.evLabel(30), "+1")
check("xsdk EV -2/3", XSDKValues.evLabel(-20), "-2/3")
check("xsdk EV +1 1/3", XSDKValues.evLabel(40), "+1 1/3")
check("xsdk EV 0", XSDKValues.evLabel(0), "0")
check("xsdk ISO 100", XSDKValues.isoLabel(100), "100")
check("xsdk ISO AUTO", XSDKValues.isoLabel(-10), "AUTO")
check("xsdk ISO AUTO 400", XSDKValues.isoLabel(-400), "AUTO 400")
check("xsdk ISO AUTO slot 2", XSDKValues.isoLabel(-2), "AUTO 2")
check("xsdk F 2.8", XSDKValues.apertureLabel(280), "f/2.8")
check("xsdk F 4", XSDKValues.apertureLabel(400), "f/4")
check("xsdk F 11", XSDKValues.apertureLabel(1100), "f/11")
check("xsdk F AUTO", XSDKValues.apertureLabel(0xFFFF), "AUTO")
check("xsdk AE A", XSDKValues.aeModeLabel(3), "A")
check("xsdk AE M", XSDKValues.aeModeLabel(1), "M")
check("xsdk error COMMUNICATION", XSDKValues.errorName(0x2001), "COMMUNICATION")
check("xsdk error BUSY", XSDKValues.errorName(0x1006), "BUSY")
check("xsdk ImageInformation is 88 bytes", MemoryLayout<FXImageInformation>.size, 88)
check("xsdk DeviceInformation is 1857 bytes", MemoryLayout<FXDeviceInformation>.size, 1857)

if failures == 0 {
    print("\n=== all unit tests PASSED ===")
    exit(0)
} else {
    print("\n=== \(failures) unit test FAILURES ===")
    exit(1)
}
