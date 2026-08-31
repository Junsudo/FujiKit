import CoreBluetooth
import Foundation

/// Drives Fujifilm's BLE remote protocol over CoreBluetooth.
///
/// The same code runs on macOS and iOS — CoreBluetooth is identical on both —
/// so the handshake can be validated against a real camera on a Mac before it
/// ships inside an iOS app.
///
/// Sequence for a secure camera (validated end to end against a GFX100RF):
///   connect → read status (provokes bonding) → ack status → identify →
///   subscribe to 12 notifications → write geotag interval → shutter.
/// Skipping any part of the subscription set makes the camera drop the link,
/// and on a first pair it also refuses to persist the registration.
public final class FujiBLEClient: NSObject {

    /// Called for every notification/indication, mainly for diagnostics.
    public var onNotification: ((CBUUID, Data) -> Void)?
    /// Fires when the camera asks for a position fix. It repeats on the
    /// interval set during the handshake until answered with `sendGeotag`.
    public var onGeotagRequested: (() -> Void)?

    /// One entry per notification the camera sent, newest last.
    public struct NotificationRecord: Sendable {
        public let date: Date
        public let characteristic: CBUUID
        public let value: Data
        public var hex: String { value.map { String(format: "%02x", $0) }.joined() }
    }
    /// Progress messages suitable for logging or a status line in the UI.
    public var onLog: ((String) -> Void)?

    private var central: CBCentralManager!
    private let queue = DispatchQueue(label: "dev.junsu.fujikit.ble")
    private let lock = NSLock()

    private var peripheral: CBPeripheral?
    private var seen: [UUID: (peripheral: CBPeripheral, camera: FujiCamera)] = [:]
    private var characteristics: [CBUUID: CBCharacteristic] = [:]

    /// Last state the delegate reported. Read this instead of calling
    /// `central.state` off the manager's queue.
    private var lastState: CBManagerState = .unknown
    private var powerContinuation: CheckedContinuation<Void, Error>?
    private var connectContinuation: CheckedContinuation<Void, Error>?
    private var discoverContinuation: CheckedContinuation<Void, Error>?
    private var pendingServices = 0
    /// Kept so an unrecognised request can be inspected after the fact — most
    /// of the twelve subscriptions have never been seen to fire, and this is how
    /// we would catch one that does.
    private var notificationHistory: [NotificationRecord] = []
    /// Last value seen on the config indication the camera uses to report
    /// whether it accepted a WiFi start request.
    private var lastWiFiStatus: Data?
    private var readContinuations: [CBUUID: CheckedContinuation<Data, Error>] = [:]
    private var writeContinuations: [CBUUID: CheckedContinuation<Void, Error>] = [:]
    private var notifyContinuations: [CBUUID: CheckedContinuation<Void, Error>] = [:]

    public override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: queue)
    }

    private func log(_ message: String) {
        onLog?(message)
    }

    /// Synchronous critical section. Kept non-async so callers in async
    /// contexts don't hold a lock across a suspension point.
    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Fails a pending continuation after `seconds` if nothing resumed it.
    ///
    /// Deliberately not built on a task group: a group only returns once every
    /// child finishes, and a child parked on `withCheckedThrowingContinuation`
    /// ignores cancellation, so a group-based timeout hangs forever instead of
    /// firing. `take` must atomically remove and return the continuation so it
    /// can never be resumed twice.
    private func scheduleTimeout<T>(_ seconds: TimeInterval, _ what: String,
                                    _ take: @escaping () -> CheckedContinuation<T, Error>?) {
        queue.asyncAfter(deadline: .now() + seconds) {
            take()?.resume(throwing: FujiError.timeout(what))
        }
    }

    // MARK: - Discovery

    /// Waits for the Bluetooth stack to come up.
    public func waitUntilReady(timeout: TimeInterval = 10) async throws {
        if locked({ lastState }) == .poweredOn { return }
        // Fallback: if the delegate callback was missed entirely, ask the
        // manager directly. Safe here because we hold no lock — doing this read
        // under the lock deadlocks against the delegate queue.
        let live = central.state
        log("bluetooth state (initial): \(live.rawValue)")
        if live == .poweredOn { return }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            // CoreBluetooth reports its initial state very soon after init, so
            // the delegate can fire before this continuation is stored. Store
            // first, then resume ourselves if we missed the callback. Resuming
            // happens outside the lock because it can synchronously run code
            // that takes the same lock.
            enum Outcome { case ready, failed(String), wait }
            let outcome: Outcome = self.locked {
                switch self.lastState {
                case .poweredOn: return .ready
                // States the delegate already reported that will never become
                // ready on their own. Without this the caller waits out the
                // whole timeout for a callback that has already happened —
                // which is what made the iOS Simulator sit on "Searching…".
                case .unsupported: return .failed("this device has no Bluetooth LE support")
                case .poweredOff: return .failed("powered off")
                case .unauthorized: return .failed("permission denied")
                default:
                    self.powerContinuation = cont
                    return .wait
                }
            }
            switch outcome {
            case .ready:
                cont.resume()
                return
            case .failed(let reason):
                cont.resume(throwing: FujiError.bluetoothUnavailable(reason))
                return
            case .wait:
                break
            }
            self.scheduleTimeout(timeout, "waiting for Bluetooth") {
                self.locked {
                    let pending = self.powerContinuation
                    self.powerContinuation = nil
                    return pending
                }
            }
        }
    }

    /// Scans for Fujifilm cameras for a fixed window and returns what was seen.
    public func scan(timeout: TimeInterval = 10) async throws -> [FujiCamera] {
        // Generous: the first run on a new build raises the OS Bluetooth
        // permission prompt, and the user needs time to answer it. Exiting
        // early leaves an orphaned dialog that no longer responds to clicks.
        try await waitUntilReady(timeout: 60)
        locked { seen.removeAll() }

        // Fast path: a camera that is already bonded and connected stops
        // advertising, so scanning would never find it. Ask CoreBluetooth for
        // peripherals already connected that expose Fujifilm's services.
        let connected = central.retrieveConnectedPeripherals(withServices: [
            FujiUUID.shutterService, FujiUUID.confService, FujiUUID.pairService,
        ])
        if let existing = connected.first {
            let camera = FujiCamera(retrieved: existing)
            locked { seen[existing.identifier] = (existing, camera) }
            log("already connected: \(camera.describeLine)")
            return [camera]
        }

        log("scanning \(Int(timeout))s for Fujifilm cameras…")
        central.scanForPeripherals(withServices: nil, options: [
            CBCentralManagerScanOptionAllowDuplicatesKey: false
        ])
        try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
        central.stopScan()

        return locked { seen.values.map(\.camera) }
    }

    /// Looks up a previously paired camera by its CoreBluetooth identifier,
    /// skipping the scan entirely.
    ///
    /// Worth trying first on launch: a bonded camera that is already connected
    /// does not advertise, and even when it does, scanning costs seconds that a
    /// remote should not spend before its shutter works.
    public func retrieveKnown(identifier: UUID) -> FujiCamera? {
        guard let peripheral = central.retrievePeripherals(withIdentifiers: [identifier]).first
        else { return nil }
        let camera = FujiCamera(retrieved: peripheral)
        locked { seen[peripheral.identifier] = (peripheral, camera) }
        log("known camera: \(camera.describeLine)")
        return camera
    }

    /// Picks the entry most likely to connect: prefer one advertising that it
    /// is ready to pair, since in registration mode the camera cycles through
    /// several advertising identities.
    public func bestCandidate(from cameras: [FujiCamera]) -> FujiCamera? {
        cameras.first(where: { $0.pairingReady }) ?? cameras.first
    }

    // MARK: - Connection

    public func connect(_ camera: FujiCamera, timeout: TimeInterval = 20, attempts: Int = 4) async throws {
        let target = locked { seen[camera.id]?.peripheral }
        guard let target else { throw FujiError.cameraNotFound }

        var lastError: Error?
        for attempt in 1...attempts {
            do {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    self.locked { self.connectContinuation = cont; self.peripheral = target }
                    self.scheduleTimeout(timeout, "connecting") {
                        self.locked {
                            let pending = self.connectContinuation
                            self.connectContinuation = nil
                            return pending
                        }
                    }
                    target.delegate = self
                    self.central.connect(target, options: nil)
                }
                log("connected (attempt \(attempt))")
                try await discoverEverything()
                return
            } catch {
                lastError = error
                log("connect attempt \(attempt)/\(attempts) failed: \(error.localizedDescription)")
                central.cancelPeripheralConnection(target)
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        throw lastError ?? FujiError.timeout("connecting")
    }

    public func disconnect() {
        if let peripheral { central.cancelPeripheralConnection(peripheral) }
        locked { characteristics.removeAll() }
    }

    private func discoverEverything(timeout: TimeInterval = 20) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.locked { self.discoverContinuation = cont; self.characteristics.removeAll() }
            self.scheduleTimeout(timeout, "discovering services") {
                self.locked {
                    let pending = self.discoverContinuation
                    self.discoverContinuation = nil
                    return pending
                }
            }
            self.peripheral?.discoverServices(nil)
        }
    }

    // MARK: - GATT primitives

    private func characteristic(_ uuid: CBUUID) throws -> CBCharacteristic {
        guard let c = locked({ characteristics[uuid] }) else { throw FujiError.characteristicMissing(uuid) }
        return c
    }

    /// Snapshot of the discovered characteristics grouped by service, with
    /// each characteristic's write/read capability. Used to hunt for the wake
    /// service tiredboffin describes as advertised only in standby.
    public func discoveredCharacteristics() -> [(service: CBUUID, characteristic: CBUUID, writable: Bool, readable: Bool, notifiable: Bool)] {
        locked {
            characteristics.values.compactMap { c in
                guard let svc = c.service?.uuid else { return nil }
                return (service: svc,
                        characteristic: c.uuid,
                        writable: c.properties.contains(.write) || c.properties.contains(.writeWithoutResponse),
                        readable: c.properties.contains(.read),
                        notifiable: c.properties.contains(.notify) || c.properties.contains(.indicate))
            }
        }
    }

    public func read(_ uuid: CBUUID, timeout: TimeInterval = 10) async throws -> Data {
        let c = try characteristic(uuid)
        guard let peripheral else { throw FujiError.notConnected }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            self.locked { self.readContinuations[uuid] = cont }
            self.scheduleTimeout(timeout, "reading \(uuid)") {
                self.locked { self.readContinuations.removeValue(forKey: uuid) }
            }
            peripheral.readValue(for: c)
        }
    }

    public func write(_ uuid: CBUUID, _ data: Data, timeout: TimeInterval = 10) async throws {
        let c = try characteristic(uuid)
        guard let peripheral else { throw FujiError.notConnected }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            // One write per characteristic at a time. Storing a second would
            // orphan the first, which is exactly how an overlapping geotag reply
            // used to strand a write until it timed out.
            let busy = self.locked { () -> Bool in
                if self.writeContinuations[uuid] != nil { return true }
                self.writeContinuations[uuid] = cont
                return false
            }
            if busy {
                cont.resume(throwing: FujiError.busy("write to \(uuid) already in flight"))
                return
            }
            self.scheduleTimeout(timeout, "writing \(uuid)") {
                self.locked { self.writeContinuations.removeValue(forKey: uuid) }
            }
            peripheral.writeValue(data, for: c, type: .withResponse)
        }
    }

    @discardableResult
    public func subscribe(_ uuid: CBUUID, timeout: TimeInterval = 10) async -> Bool {
        guard let c = try? characteristic(uuid), let peripheral else { return false }
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.locked { self.notifyContinuations[uuid] = cont }
                self.scheduleTimeout(timeout, "subscribing \(uuid)") {
                    self.locked { self.notifyContinuations.removeValue(forKey: uuid) }
                }
                peripheral.setNotifyValue(true, for: c)
            }
            return true
        } catch {
            return false
        }
    }

    // MARK: - Protocol

    /// Reads the encrypted status characteristic, retrying while OS-level
    /// bonding completes. The first attempt is what raises the passkey prompt
    /// on both the camera and this device.
    private func readStatusAwaitingBond(attempts: Int = 6, gap: TimeInterval = 10) async throws -> Data {
        for attempt in 1...attempts {
            do {
                let value = try await read(FujiUUID.status)
                log("encrypted read ok on attempt \(attempt)")
                return value
            } catch {
                log("attempt \(attempt)/\(attempts): still bonding — confirm the passkey on BOTH the camera and this device")
                try? await Task.sleep(nanoseconds: UInt64(gap * 1_000_000_000))
            }
        }
        throw FujiError.bondingFailed
    }

    /// Runs the full session handshake. Must complete before the shutter works,
    /// and on a first pair it is what makes the camera persist the registration.
    public func performHandshake(clientName: String) async throws {
        let status = try await readStatusAwaitingBond()
        log("status = \(status.hexString)")
        if status.count == 4 {
            let ack = Data([status[0], status[1], status[2], 0x20])
            try await write(FujiUUID.status, ack)
            log("ack \(ack.hexString) accepted")
        }

        try await write(FujiUUID.identify, Data(clientName.utf8))
        log("identified as \(clientName)")

        let subscriptions: [CBUUID] = [
            FujiUUID.ind1, FujiUUID.ind2, FujiUUID.not1, FujiUUID.geotagUpdate,
            FujiUUID.not4, FujiUUID.not5, FujiUUID.not6, FujiUUID.not7,
            FujiUUID.not8, FujiUUID.not9, FujiUUID.not10, FujiUUID.geotagInterval,
        ]
        var ok = 0
        for uuid in subscriptions where await subscribe(uuid) { ok += 1 }
        log("subscribed \(ok)/\(subscriptions.count) notifications")

        var interval = fujiGeotagIntervalSeconds.littleEndian
        let intervalData = Data(bytes: &interval, count: MemoryLayout<UInt16>.size)
        try await write(FujiUUID.geotagInterval, intervalData)
        log("geotag interval set")
    }

    /// Nudges the camera out of "Bluetooth during power off" standby.
    ///
    /// A camera in that state answers BLE and finishes the handshake but
    /// returns 0x0080 (busy) to a `startCameraWiFi` request. Writing 0x01 to
    /// the standalone wake characteristic clears the standby flag, and a
    /// second `startCameraWiFi` call succeeds. Discovered empirically on
    /// GFX100RF secure firmware.
    public func wake() async throws {
        try await write(FujiUUID.wakeChar, Data([0x01]))
        // The camera needs a beat to move out of standby before it will
        // accept subsequent writes — a shorter delay works but occasionally
        // races the state machine on this body.
        try? await Task.sleep(nanoseconds: 1_500_000_000)
    }

    /// Focus, expose, release. Two writes per phase: marker then parameter.
    ///
    /// The timeout is deliberately generous because the camera stops answering
    /// shutter writes while an exposure is in progress. With a long shutter
    /// speed set on the body (30s, or bulb) a write can block for that whole
    /// time, so a short timeout reports failure on a perfectly healthy camera.
    public func fireShutter(holdMilliseconds: UInt64 = 300,
                            timeout: TimeInterval = 25) async throws {
        try await write(FujiUUID.shutter, FujiShutterPayload.command, timeout: timeout)
        try await write(FujiUUID.shutter, FujiShutterPayload.press, timeout: timeout)
        try? await Task.sleep(nanoseconds: holdMilliseconds * 1_000_000)
        try await write(FujiUUID.shutter, FujiShutterPayload.command, timeout: timeout)
        try await write(FujiUUID.shutter, FujiShutterPayload.release, timeout: timeout)
        log("shutter fired")
    }

    /// Everything the camera has told us this session.
    public func notifications() -> [NotificationRecord] {
        locked { notificationHistory }
    }

    /// The history as plain text, one line per notification, ready to share or
    /// paste into a bug report.
    public func notificationLogText() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return notifications()
            .map { "\(formatter.string(from: $0.date))  \($0.characteristic)  \($0.hex)" }
            .joined(separator: "\n")
    }

    /// Sends a position and clock reading to the camera.
    ///
    /// Packet layout (little-endian), as used by Fujifilm's own apps:
    ///   int32 latitude  (degrees x 1e7)
    ///   int32 longitude (degrees x 1e7)
    ///   int32 altitude  (metres)
    ///   4 bytes padding
    ///   uint16 year, uint8 month, day, hour, minute, second
    ///
    /// This both geotags pictures and sets the camera's clock, which is why the
    /// timestamp rides along with the coordinates.
    public func sendGeotag(latitude: Double, longitude: Double, altitude: Double,
                           date: Date = Date(), calendar: Calendar = .current) async throws {
        var packet = Data()
        func appendInt32(_ value: Int32) {
            var little = value.littleEndian
            packet.append(Data(bytes: &little, count: 4))
        }
        appendInt32(Int32((latitude * 10_000_000).rounded()))
        appendInt32(Int32((longitude * 10_000_000).rounded()))
        appendInt32(Int32(altitude.rounded()))
        packet.append(Data(repeating: 0, count: 4))

        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        var year = UInt16(parts.year ?? 2000).littleEndian
        packet.append(Data(bytes: &year, count: 2))
        packet.append(UInt8(parts.month ?? 1))
        packet.append(UInt8(parts.day ?? 1))
        packet.append(UInt8(parts.hour ?? 0))
        packet.append(UInt8(parts.minute ?? 0))
        packet.append(UInt8(parts.second ?? 0))

        try await write(FujiUUID.geotagWrite, packet)
        log("geotag sent: \(String(format: "%.5f, %.5f", latitude, longitude))")
    }

    /// Reads every readable characteristic and returns them as
    /// (service, characteristic, value). Diagnostic only: this is how you find
    /// out what the camera is willing to tell you over BLE, as opposed to the
    /// much richer property set it exposes over PTP on USB.
    public func dumpReadable() async -> [(service: CBUUID, characteristic: CBUUID, value: Data)] {
        guard let peripheral else { return [] }
        var out: [(CBUUID, CBUUID, Data)] = []
        for service in peripheral.services ?? [] {
            for characteristic in service.characteristics ?? [] {
                guard characteristic.properties.contains(.read) else { continue }
                if let value = try? await read(characteristic.uuid, timeout: 5) {
                    out.append((service.uuid, characteristic.uuid, value))
                }
            }
        }
        return out
    }

    /// Fires `count` frames spaced `seconds` apart.
    ///
    /// The wait is measured from the end of one frame to the start of the next.
    /// Spacing must exceed the shutter speed set on the body — the camera will
    /// not accept a new trigger mid-exposure, so a 5s interval against a 20s
    /// exposure just waits on the body. Cancelling the surrounding task stops
    /// the run.
    /// `progress` reports frames completed so a UI can show a counter.
    public func shootInterval(count: Int, seconds: TimeInterval,
                              progress: ((Int) -> Void)? = nil) async throws {
        // count <= 0 means run until cancelled, which is how an open-ended
        // timelapse is expressed.
        let unlimited = count <= 0
        var frame = 0
        while unlimited || frame < count {
            frame += 1
            try Task.checkCancellation()
            do {
                try await fireShutter()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Observed on a GFX100RF at a 20s shutter speed: the shutter
                // characteristic stops accepting writes until the exposure
                // finishes. One retry after a pause recovers the frame instead
                // of ending the whole run.
                log("frame \(frame) failed (\(error.localizedDescription)); retrying once")
                try await Task.sleep(nanoseconds: 3_000_000_000)
                try await fireShutter()
            }
            progress?(frame)
            if unlimited || frame < count {
                try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            }
        }
    }

    /// Holds the shutter open for `seconds`, for a bulb exposure.
    ///
    /// The body must be set to BULB (B) for this to run the full duration;
    /// at a fixed shutter speed the camera ends the exposure on its own and the
    /// release is simply a no-op.
    public func bulbExposure(seconds: TimeInterval) async throws {
        log("bulb: holding \(Int(seconds))s")
        try await fireShutter(holdMilliseconds: UInt64(max(0, seconds) * 1000),
                              timeout: max(25, seconds + 15))
    }

    /// Credentials for the camera's own access point.
    public struct CameraWiFi: Sendable {
        public let ssid: String
        public let passphrase: String?
        /// The camera's AP does not broadcast, which matters when joining it.
        public let isHidden = true
    }

    /// Brings up the camera's WiFi access point and returns how to join it.
    ///
    /// The camera keeps its SSID and passphrase in readable characteristics and
    /// starts the AP when a small command is written to the shutter service.
    /// This is the step that makes wireless transfer possible at all: without
    /// it the camera has no network, and joining someone's router instead is at
    /// the mercy of whatever that router allows between clients.
    /// Asks the camera to bring its access point up.
    ///
    /// `opcode` is the two-byte command written to the shutter service's
    /// command register. It is not a single "start WiFi" switch: Fujifilm's own
    /// tooling sends several different commands here — shooting, image
    /// transfer, firmware update — and every one of them raises an access
    /// point, but they arm different services behind it. `04 00` is the value
    /// libfuji uses; the mapping is not documented anywhere, so it is a
    /// parameter rather than a constant.
    public func startCameraWiFi(opcode: [UInt8] = [0x04, 0x00]) async throws -> CameraWiFi {
        let ssidData = try await read(FujiUUID.wifiSSID)
        let ssid = Self.trimmedString(ssidData)
        guard !ssid.isEmpty else { throw FujiError.notConnected }

        locked { lastWiFiStatus = nil }

        // Ask the camera to bring the access point up.
        try await write(FujiUUID.wifiTrigger, Data(opcode))
        log("camera WiFi requested for \(ssid) with opcode \(opcode.map { String(format: "%02x", $0) }.joined())")

        // The camera answers on the config indication a few seconds later:
        // first byte 1 means the access point is coming up, 0 means it declined
        // because it is busy. Reading the passphrase without checking this is
        // what made an unstarted AP look like success.
        var status: Data?
        for _ in 0..<20 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if let seen = locked({ lastWiFiStatus }) { status = seen; break }
        }

        guard let first = status?.first else {
            throw FujiError.timeout("camera never answered the WiFi request")
        }
        guard first != 0 else {
            // Report the whole reply: the second byte carries a reason we have
            // not decoded, and seeing it is how the cause gets narrowed down.
            let recent = notifications().suffix(6)
                .map { "\($0.characteristic.uuidString.prefix(8))=\($0.hex)" }
                .joined(separator: " ")
            throw FujiError.busy("camera declined to start WiFi (reply \(status!.hexString)). "
                                 + "Recent notifications: \(recent)")
        }
        log("camera reported WiFi status \(status!.hexString)")

        let passphrase = (try? await read(FujiUUID.wifiPassword)).map(Self.trimmedString)
        return CameraWiFi(ssid: ssid, passphrase: (passphrase?.isEmpty == false) ? passphrase : nil)
    }

    /// Reads a characteristic that holds a C string padded with zeros.
    static func trimmedString(_ data: Data) -> String {
        let bytes = data.prefix { $0 != 0 }
        return String(decoding: bytes, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Half-press to drive autofocus without exposing. Hold ends at
    /// `releaseShutter()`.
    public func focus() async throws {
        try await write(FujiUUID.shutter, FujiShutterPayload.command)
        try await write(FujiUUID.shutter, FujiShutterPayload.focus)
    }

    /// Presses the shutter and leaves it held. Pair with `releaseShutter()`.
    ///
    /// With the body's drive mode set to CH or CL this is what produces a burst:
    /// the camera keeps firing for as long as the button stays down.
    public func holdShutter() async throws {
        try await write(FujiUUID.shutter, FujiShutterPayload.command)
        try await write(FujiUUID.shutter, FujiShutterPayload.press)
        log("shutter held")
    }

    /// Lets go of a held focus or exposure.
    public func releaseShutter() async throws {
        try await write(FujiUUID.shutter, FujiShutterPayload.command)
        try await write(FujiUUID.shutter, FujiShutterPayload.release)
    }
}

// MARK: - CBCentralManagerDelegate

extension FujiBLEClient: CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state = central.state
        lock.lock()
        lastState = state
        let cont = powerContinuation
        powerContinuation = nil
        lock.unlock()
        log("bluetooth state: \(state.rawValue)")
        switch state {
        case .poweredOn: cont?.resume()
        case .unauthorized:
            cont?.resume(throwing: FujiError.bluetoothUnavailable(
                "permission denied — the host app needs NSBluetoothAlwaysUsageDescription and user approval"))
        case .poweredOff: cont?.resume(throwing: FujiError.bluetoothUnavailable("powered off"))
        case .unsupported:
            // No BLE hardware — the iOS Simulator, for one. Fail immediately
            // instead of making the caller wait out a timeout.
            cont?.resume(throwing: FujiError.bluetoothUnavailable(
                "this device has no Bluetooth LE support"))
        default: break
        }
    }

    public func centralManager(_ central: CBCentralManager,
                               didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any],
                               rssi RSSI: NSNumber) {
        guard let camera = FujiCamera(peripheral: peripheral, advertisementData: advertisementData) else { return }
        lock.lock()
        let isNew = seen[peripheral.identifier] == nil
        seen[peripheral.identifier] = (peripheral, camera)
        lock.unlock()
        if isNew { log("  * \(camera.describeLine)") }
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        lock.lock(); let cont = connectContinuation; connectContinuation = nil; lock.unlock()
        cont?.resume()
    }

    public func centralManager(_ central: CBCentralManager,
                               didFailToConnect peripheral: CBPeripheral, error: Error?) {
        lock.lock(); let cont = connectContinuation; connectContinuation = nil; lock.unlock()
        cont?.resume(throwing: error ?? FujiError.notConnected)
    }

    public func centralManager(_ central: CBCentralManager,
                               didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        // Fail every in-flight operation so callers see the drop immediately
        // rather than waiting out a timeout.
        lock.lock()
        let reads = readContinuations; readContinuations.removeAll()
        let writes = writeContinuations; writeContinuations.removeAll()
        let notifies = notifyContinuations; notifyContinuations.removeAll()
        let connectCont = connectContinuation; connectContinuation = nil
        let discoverCont = discoverContinuation; discoverContinuation = nil
        lock.unlock()

        let failure = error ?? FujiError.notConnected
        reads.values.forEach { $0.resume(throwing: failure) }
        writes.values.forEach { $0.resume(throwing: failure) }
        notifies.values.forEach { $0.resume(throwing: failure) }
        connectCont?.resume(throwing: failure)
        discoverCont?.resume(throwing: failure)
        log("disconnected")
    }
}

// MARK: - CBPeripheralDelegate

extension FujiBLEClient: CBPeripheralDelegate {
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let services = peripheral.services, error == nil else {
            finishDiscovery(error ?? FujiError.notConnected)
            return
        }
        lock.lock(); pendingServices = services.count; lock.unlock()
        if services.isEmpty { finishDiscovery(nil); return }
        services.forEach { peripheral.discoverCharacteristics(nil, for: $0) }
    }

    public func peripheral(_ peripheral: CBPeripheral,
                           didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        lock.lock()
        for c in service.characteristics ?? [] { characteristics[c.uuid] = c }
        pendingServices -= 1
        let done = pendingServices <= 0
        lock.unlock()
        if done { finishDiscovery(nil) }
    }

    private func finishDiscovery(_ error: Error?) {
        lock.lock(); let cont = discoverContinuation; discoverContinuation = nil
        let count = characteristics.count; lock.unlock()
        guard let cont else { return }
        if let error { cont.resume(throwing: error) } else {
            log("discovered \(count) characteristics")
            cont.resume()
        }
    }

    public func peripheral(_ peripheral: CBPeripheral,
                           didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let uuid = characteristic.uuid
        lock.lock(); let cont = readContinuations.removeValue(forKey: uuid); lock.unlock()
        if let cont {
            if let error { cont.resume(throwing: error) }
            else { cont.resume(returning: characteristic.value ?? Data()) }
            return
        }
        if let value = characteristic.value {
            if uuid == FujiUUID.ind1 { locked { lastWiFiStatus = value } }
            let record = NotificationRecord(date: Date(), characteristic: uuid, value: value)
            locked {
                notificationHistory.append(record)
                if notificationHistory.count > 500 { notificationHistory.removeFirst() }
            }
            onNotification?(uuid, value)
            // 0x0001 on the geotag characteristic means "send me a fix".
            if uuid == FujiUUID.geotagUpdate, value.count >= 2, value[0] == 0x01, value[1] == 0x00 {
                onGeotagRequested?()
            }
        }
    }

    public func peripheral(_ peripheral: CBPeripheral,
                           didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        lock.lock(); let cont = writeContinuations.removeValue(forKey: characteristic.uuid); lock.unlock()
        if let error { cont?.resume(throwing: error) } else { cont?.resume() }
    }

    public func peripheral(_ peripheral: CBPeripheral,
                           didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        lock.lock(); let cont = notifyContinuations.removeValue(forKey: characteristic.uuid); lock.unlock()
        if let error { cont?.resume(throwing: error) } else { cont?.resume() }
    }
}

// MARK: - Helpers

extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
