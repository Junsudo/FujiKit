import Foundation
import ImageCaptureCore

/// Talks to a Fujifilm camera over USB using ImageCaptureCore.
///
/// This is the transfer-and-settings half of the project, deliberately separate
/// from the BLE remote: the camera exposes shooting settings only over PTP, and
/// PTP only over USB (or WiFi, which is not in play here).
///
/// ImageCaptureCore is the same framework on macOS and iOS, so the client is
/// validated on a Mac against the real body and then reused unchanged in the
/// iOS app — the same approach that worked for the BLE side.
public final class FujiPTPClient: NSObject {

    /// Progress and diagnostics for a log view.
    public var onLog: ((String) -> Void)?
    /// Fires when the set of visible cameras changes.
    public var onCamerasChanged: (([FujiUSBCamera]) -> Void)?

    private let browser = ICDeviceBrowser()
    private var cameras: [ICCameraDevice] = []
    private var opened: ICCameraDevice?
    /// The open device, for the settings extension in this module.
    var openedDevice: ICCameraDevice? { opened }

    private let lock = NSLock()
    private var openContinuation: CheckedContinuation<Void, Error>?
    private var contentsContinuation: CheckedContinuation<Void, Error>?
    private var downloadContinuations: [String: CheckedContinuation<URL, Error>] = [:]

    public override init() {
        super.init()
        browser.delegate = self
        // Explicit local-camera mask. The two enums live in the same bitfield,
        // so OR them; an empty/misconfigured mask silently reports nothing.
        // Scanner is included because the camera enumerates as one in USB RAW
        // CONV. mode; without it the didAdd delegate is never called and the
        // camera looks absent.
        let raw = ICDeviceTypeMask.camera.rawValue
               | ICDeviceTypeMask.scanner.rawValue
               | ICDeviceLocationTypeMask.local.rawValue
        browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue: raw) ?? .camera
    }

    private func log(_ message: String) { onLog?(message) }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: - Discovery

    public func startBrowsing() {
        log("looking for a USB camera…")
        #if os(iOS)
        // Ask before browsing, not after finding something. iOS will not list a
        // connected camera until the app has permission, so requesting it at
        // open() time waits for a device that can never appear — and the
        // prompt never shows.
        browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue:
            ICDeviceTypeMask.camera.rawValue
            | ICDeviceLocationTypeMask.local.rawValue)!
        Task { [weak self] in
            try? await self?.requestAuthorization()
            self?.browser.start()
        }
        #else
        browser.start()
        #endif
    }

    public func stopBrowsing() {
        browser.stop()
    }

    /// Cameras currently attached, in the order the framework reported them.
    public func visibleCameras() -> [FujiUSBCamera] {
        locked { cameras.enumerated().map { FujiUSBCamera(index: $0.offset, device: $0.element) } }
    }

    #if os(iOS)
    /// Asks the user for access to the attached camera.
    ///
    /// iOS gates a connected camera behind two separate permissions — reading
    /// its contents, and controlling it — and both live on the browser rather
    /// than the device. Skipping them leaves a session that opens successfully
    /// and then denies every request, which reads as a camera refusing us for
    /// protocol reasons rather than a missing permission.
    public func requestAuthorization() async throws {
        let contents = await withCheckedContinuation { (cont: CheckedContinuation<ICAuthorizationStatus, Never>) in
            browser.requestContentsAuthorization { cont.resume(returning: $0) }
        }
        log("contents permission: \(contents.rawValue)")
        let control = await withCheckedContinuation { (cont: CheckedContinuation<ICAuthorizationStatus, Never>) in
            browser.requestControlAuthorization { cont.resume(returning: $0) }
        }
        log("control permission: \(control.rawValue)")

        // Do not throw on a refusal here: browsing still has to start so the
        // user can see the camera and the app can explain itself. The write
        // path reports the denial when it actually bites.
        if control != .authorized {
            log("iOS has not granted camera control (\(control.rawValue)) — "
              + "allow it in Settings if writing fails")
        }
    }
    #endif

    // MARK: - Session

    /// Opens a session with the camera. Everything else requires this first.
    public func open(_ camera: FujiUSBCamera, timeout: TimeInterval = 20) async throws {
        let device = locked { cameras.first { $0.name == camera.name } } ?? camera.device
        device.delegate = self
        opened = device

        #if os(iOS)
        try await requestAuthorization()
        #endif

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            locked { openContinuation = cont }
            scheduleTimeout(timeout, "opening session") {
                self.locked {
                    let pending = self.openContinuation
                    self.openContinuation = nil
                    return pending
                }
            }
            device.requestOpenSession()
        }
        log("session open: \(device.name ?? "camera")")
    }

    public func close() {
        opened?.requestCloseSession()
        opened = nil
    }

    /// Waits for the camera to finish enumerating the card.
    ///
    /// The framework reports files asynchronously after the session opens, so
    /// asking for `mediaFiles` too early returns an empty list rather than an
    /// error — which reads as "no photos" and is worth avoiding.
    public func waitForContents(timeout: TimeInterval = 60) async throws {
        guard let device = opened else { throw FujiPTPError.notConnected }
        if device.mediaFiles?.isEmpty == false { return }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            locked { contentsContinuation = cont }
            scheduleTimeout(timeout, "reading the card") {
                self.locked {
                    let pending = self.contentsContinuation
                    self.contentsContinuation = nil
                    return pending
                }
            }
        }
    }

    /// Files on the card, newest last.
    ///
    /// `mediaFiles` is the convenient flattened list, but it comes back empty on
    /// some bodies and connection modes, so fall back to walking the folder
    /// tree — that is the authoritative view of the card.
    public func files() -> [FujiPTPFile] {
        guard let device = opened else { return [] }

        let flattened = (device.mediaFiles ?? []).compactMap { $0 as? ICCameraFile }
        if !flattened.isEmpty { return flattened.map(FujiPTPFile.init) }

        var found: [ICCameraFile] = []
        func walk(_ items: [ICCameraItem]) {
            for item in items {
                if let file = item as? ICCameraFile {
                    found.append(file)
                } else if let folder = item as? ICCameraFolder {
                    walk(folder.contents ?? [])
                }
            }
        }
        walk(device.contents ?? [])
        return found.map(FujiPTPFile.init)
    }

    /// What the framework can tell us about the attached camera, for working out
    /// why a card looks empty.
    public func describeSession() -> String {
        guard let device = opened else { return "no session" }
        var parts: [String] = []
        parts.append("name=\(device.name ?? "?")")
        parts.append("mediaFiles=\(device.mediaFiles?.count ?? -1)")
        parts.append("contents=\(device.contents?.count ?? -1)")
        parts.append("hasOpenSession=\(device.hasOpenSession)")
        parts.append("transport=\(device.transportType ?? "?")")
        return parts.joined(separator: "  ")
    }

    // MARK: - Download

    /// Downloads one file into `directory` and returns where it landed.
    public func download(_ file: FujiPTPFile, to directory: URL,
                         timeout: TimeInterval = 300) async throws -> URL {
        guard opened != nil else { throw FujiPTPError.notConnected }
        let name = file.name
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            locked { downloadContinuations[name] = cont }
            scheduleTimeout(timeout, "downloading \(name)") {
                self.locked { self.downloadContinuations.removeValue(forKey: name) }
            }
            let options: [ICDownloadOption: Any] = [
                .downloadsDirectoryURL: directory,
                .saveAsFilename: name,
                .overwrite: true,
            ]
            file.file.requestDownload(options: options) { [weak self] savedName, error in
                guard let self else { return }
                let pending = self.locked { self.downloadContinuations.removeValue(forKey: name) }
                if let error {
                    pending?.resume(throwing: error)
                } else {
                    let url = directory.appendingPathComponent(savedName ?? name)
                    self.log("downloaded \(savedName ?? name)")
                    pending?.resume(returning: url)
                }
            }
        }
    }

    // MARK: - Helpers

    private func scheduleTimeout<T>(_ seconds: TimeInterval, _ what: String,
                                    _ take: @escaping () -> CheckedContinuation<T, Error>?) {
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
            take()?.resume(throwing: FujiPTPError.timeout(what))
        }
    }
}

// MARK: - Browser delegate

extension FujiPTPClient: ICDeviceBrowserDelegate {
    public func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice,
                              moreComing: Bool) {
        log("didAdd: name=\(device.name ?? "?") type=\(device.type.rawValue) isCamera=\(device is ICCameraDevice)")
        if let camera = device as? ICCameraDevice {
            locked { cameras.append(camera) }
            log("found \(camera.name ?? "camera")")
            if !moreComing { onCamerasChanged?(visibleCameras()) }
        }
        // Logging above already tells us what type it thinks the device is.
    }

    public func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice,
                              moreGoing: Bool) {
        locked { cameras.removeAll { $0 === device } }
        if opened === device { opened = nil }
        log("removed \(device.name ?? "camera")")
        if !moreGoing { onCamerasChanged?(visibleCameras()) }
    }
}

// MARK: - Device delegate

extension FujiPTPClient: ICCameraDeviceDelegate {
    public func device(_ device: ICDevice, didOpenSessionWithError error: (any Error)?) {
        let cont = locked { () -> CheckedContinuation<Void, Error>? in
            let pending = openContinuation
            openContinuation = nil
            return pending
        }
        if let error { cont?.resume(throwing: error) } else { cont?.resume() }
    }

    public func device(_ device: ICDevice, didCloseSessionWithError error: (any Error)?) {}
    public func didRemove(_ device: ICDevice) {}

    public func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        log("card catalog ready: \(device.mediaFiles?.count ?? 0) files")
        let cont = locked { () -> CheckedContinuation<Void, Error>? in
            let pending = contentsContinuation
            contentsContinuation = nil
            return pending
        }
        cont?.resume()
    }

    public func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {}
    public func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {}
    public func cameraDevice(_ camera: ICCameraDevice,
                             didReceiveThumbnail thumbnail: CGImage?,
                             for item: ICCameraItem, error: (any Error)?) {}
    public func cameraDevice(_ camera: ICCameraDevice,
                             didReceiveMetadata metadata: [AnyHashable: Any]?,
                             for item: ICCameraItem, error: (any Error)?) {}
    public func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    public func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    public func cameraDevice(_ camera: ICCameraDevice,
                             didReceivePTPEvent eventData: Data) {}
    public func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {}
    public func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}
}
