import CoreBluetooth

/// GATT identifiers for Fujifilm's BLE remote protocol.
///
/// Verified against a real GFX100RF (firmware 1.12): every UUID below was
/// present in the camera's service table. Protocol reverse-engineered by the
/// furble project (gkoh/furble, MIT).
public enum FujiUUID {
    /// BLE manufacturer identifier Fujifilm cameras advertise under.
    public static let companyID: UInt16 = 0x04D8

    // Advertised service UUIDs, used to tell the two protocol variants apart.
    public static let advSecure = CBUUID(string: "A9D2B304-E8D6-4902-8336-352B772D7597")
    public static let advBasicCR = CBUUID(string: "AF854C2E-B214-458E-97E2-912C4ECF2CB8")
    public static let advBasicXApp = CBUUID(string: "117C4142-EDD4-4C77-8696-DD18EEBB770A")

    // Pairing service. The secure variant hosts identify/status here.
    public static let pairService = CBUUID(string: "123D8F06-62A1-4935-9322-833C531EE225")
    public static let identify = CBUUID(string: "85B9163E-62D1-49FF-A6F5-054B4630D4A1")
    public static let pairToken = CBUUID(string: "ABA356EB-9633-4E60-B73F-F52516DBD671")
    /// Encrypted. Reading it is what provokes OS-level bonding.
    public static let status = CBUUID(string: "F557D96B-8284-4667-8793-B971C1DECA2A")

    // Configuration service carrying most subscriptions.
    public static let confService = CBUUID(string: "4C0020FE-F3B6-40DE-ACC9-77D129067B14")
    public static let ind1 = CBUUID(string: "A68E3F66-0FCC-4395-8D4C-AA980B5877FA")
    public static let ind2 = CBUUID(string: "BD17BA04-B76B-4892-A545-B73BA1F74DAE")
    public static let not1 = CBUUID(string: "F9150137-5D40-4801-A8DC-F7FC5B01DA50")
    public static let geotagUpdate = CBUUID(string: "AD06C7B7-F41A-46F4-A29A-712055319122")
    public static let not6 = CBUUID(string: "E6692C5C-B7CD-44F4-95FC-EDA07CE32560")

    // Secondary notification service.
    public static let notxService = CBUUID(string: "4E941240-D01D-46B9-A5EA-67636806830B")
    public static let not4 = CBUUID(string: "BF6DC9CF-3606-4EC9-A4C8-D77576E93EA4")
    public static let not5 = CBUUID(string: "75823784-FBB7-4B71-ABAE-CD9A34072E3C")
    public static let not7 = CBUUID(string: "AAB609C4-94DD-4D89-BC60-665D5090B828")
    public static let not8 = CBUUID(string: "2A125640-706D-4DD1-B420-C0F4AB93C361")
    public static let not9 = CBUUID(string: "82A9F452-C5CE-4EF5-8203-3FC9A47F8171")
    public static let not10 = CBUUID(string: "DEEF7187-3F43-4364-9E22-11A8C8A15951")
    public static let geotagInterval = CBUUID(string: "C95D91AE-B247-4D6D-8661-7DD5D6A0F85B")

    // Geotag service. The camera asks for a fix via `geotagUpdate` on the
    // config service and expects the reply written here.
    public static let geotagService = CBUUID(string: "3B46EC2B-48BA-41FD-B1B8-ED860B60D22B")
    public static let geotagWrite = CBUUID(string: "0F36EC14-29E5-411A-A1B6-64EE8383F090")

    // Camera-hosted WiFi (SoftAP). The camera publishes its own SSID and
    // passphrase over BLE, and a write to `wifiTrigger` brings the access point
    // up — this is how the official app gets onto the camera's network without
    // the user typing anything.
    /// SSID of the camera's own access point. Same characteristic as `not4`,
    /// which we already subscribe to; it is readable as a UTF-8 string.
    public static let wifiSSID = CBUUID(string: "BF6DC9CF-3606-4EC9-A4C8-D77576E93EA4")
    public static let wifiPassword = CBUUID(string: "E809256A-915C-4967-92E8-53B7D4CAD213")
    /// Write {0x04, 0x00} here to start the access point. Lives in the shutter
    /// service alongside the release characteristic.
    public static let wifiTrigger = CBUUID(string: "600655E6-3637-42F1-8FB2-44EFC5C63B13")

    // Shutter service.
    public static let shutterService = CBUUID(string: "6514EB81-4E8F-458D-AA2A-E691336CDFAC")
    public static let shutter = CBUUID(string: "7FCF49C6-4FF0-4777-A03D-1A79166AF7A8")

    /// Standalone service+characteristic pair the camera advertises only in
    /// "Bluetooth during power off" standby. Writing a single 0x01 to
    /// `wakeChar` moves the camera out of standby, after which a normal
    /// `startCameraWiFi` accepts. Discovered on GFX100RF secure firmware —
    /// not in filmkit, furble, or libfuji.
    public static let wakeService = CBUUID(string: "3B46EC2B-48BA-41FD-B1B8-ED860B60D22B")
    public static let wakeChar = CBUUID(string: "0F36EC14-29E5-411A-A1B6-64EE8383F090")
}

/// Payloads written to the shutter characteristic. Each action is two writes:
/// the command marker followed by the parameter.
public enum FujiShutterPayload {
    public static let command = Data([0x01, 0x00])
    public static let release = Data([0x00, 0x00])
    public static let press = Data([0x02, 0x00])
    public static let focus = Data([0x03, 0x00])
}

/// Seconds between geotag pushes. The camera refuses to hold the link open
/// unless this is written during setup.
public let fujiGeotagIntervalSeconds: UInt16 = 10
