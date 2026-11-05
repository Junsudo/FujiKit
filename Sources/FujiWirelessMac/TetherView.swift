import AppKit
import FujiPTP
import FujiXSDK
import SwiftUI

/// Wireless tethered shooting through the FUJIFILM Camera Control SDK.
///
/// A separate path from the XApp session in `Session`: the camera sits in
/// WIRELESS TETHER SHOOTING FIXED on a shared network (a phone or Mac hotspot
/// is enough) and offers its full control set. One background thread owns the
/// image pump; settings go through the same camera object, which serialises
/// SDK calls with its own lock.
@MainActor
final class TetherSession: ObservableObject {
    enum Phase: Equatable {
        case idle
        case searching(attempt: Int)
        case connected(String)
        case failed(String)
    }

    struct ControlState {
        var value: Int?
        var options: [Int] = []
    }

    struct Banner: Equatable {
        let text: String
        let tone: NoticeTone
        let id = UUID()
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var frame: NSImage?
    @Published private(set) var fps: Double = 0
    @Published private(set) var controls: [String: ControlState] = [:]
    @Published private(set) var banner: Banner?
    @Published private(set) var isShooting = false
    @Published private(set) var isFocusing = false
    @Published private(set) var lastShot: NSImage?
    @Published private(set) var savedCount = 0
    @Published private(set) var log: [String] = []
    @Published var cameraIP = ""
    @Published var pcPriority = false { didSet { applyPriority() } }

    private var camera: XSDKCamera?
    private var searchTask: Task<Void, Never>?
    private let pumpFlag = PumpFlag()
    private var pumpThread: Thread?

    /// Written by the main actor, read by the pump thread.
    private final class PumpFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var running = false
        private var framePending = false
        var isRunning: Bool {
            get { lock.lock(); defer { lock.unlock() }; return running }
            set { lock.lock(); running = newValue; lock.unlock() }
        }
        /// True when the previous frame has reached the screen; a slow UI
        /// drops frames instead of queueing them.
        func claimFrame() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if framePending { return false }
            framePending = true
            return true
        }
        func frameShown() { lock.lock(); framePending = false; lock.unlock() }
    }

    static let saveFolder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Downloads/FujiTether", isDirectory: true)

    init() {
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.disconnect() }
        }
    }

    private func note(_ line: String) {
        log.append(line)
        if log.count > 200 { log.removeFirst(log.count - 200) }
    }

    private func show(_ text: String, _ tone: NoticeTone) {
        let b = Banner(text: text, tone: tone)
        banner = b
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if self.banner == b { self.banner = nil }
        }
    }

    // MARK: Connecting

    func connect() {
        guard searchTask == nil, camera == nil else { return }
        let ip = cameraIP.trimmingCharacters(in: .whitespaces)
        let interface: FujiXSDK.Interface = ip.isEmpty ? .wifiLocal : .wifiIP(ip)
        phase = .searching(attempt: 1)
        searchTask = Task {
            defer { self.searchTask = nil }
            let result = await Task.detached { () -> Result<String, Error> in
                do { return .success(try FujiXSDK.load()) } catch { return .failure(error) }
            }.value
            if case .failure(let e) = result {
                self.phase = .failed(e.localizedDescription)
                return
            }
            var attempt = 1
            while !Task.isCancelled {
                self.phase = .searching(attempt: attempt)
                let found = await Task.detached { () -> Result<Int, Error> in
                    do { return .success(try FujiXSDK.detect(interface)) } catch { return .failure(error) }
                }.value
                switch found {
                case .failure(let e):
                    self.phase = .failed(e.localizedDescription)
                    return
                case .success(let n) where n > 0:
                    await self.open()
                    return
                default:
                    attempt += 1
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
            self.phase = .idle
        }
    }

    func cancelSearch() {
        searchTask?.cancel()
    }

    private func open() async {
        let cam = XSDKCamera()
        let priority = pcPriority ? 2 : 1
        let opened = await Task.detached { () -> Result<XSDKCamera.Info, Error> in
            do {
                let info = try cam.open()
                try? cam.setPriority(priority)
                try? cam.setMediaRecord(1)      // keep RAW + JPEG on the card too
                try? cam.startLiveView()
                return .success(info)
            } catch { return .failure(error) }
        }.value
        switch opened {
        case .failure(let e):
            phase = .failed(e.localizedDescription)
        case .success(let info):
            camera = cam
            phase = .connected("\(info.product) · \(info.framework)")
            note("connected: \(info.product) fw \(info.firmware) via \(info.framework)")
            try? FileManager.default.createDirectory(at: Self.saveFolder, withIntermediateDirectories: true)
            startPump(cam)
        }
    }

    func disconnect() {
        pumpFlag.isRunning = false
        searchTask?.cancel()
        let cam = camera
        camera = nil
        Task.detached {
            try? cam?.stopLiveView()
            cam?.close()
        }
        phase = .idle
        frame = nil
        controls = [:]
        fps = 0
    }

    private func connectionLost(_ error: Error) {
        pumpFlag.isRunning = false
        let cam = camera
        camera = nil
        Task.detached { cam?.close() }
        phase = .failed("Connection lost — \(error.localizedDescription)")
        frame = nil
        fps = 0
    }

    private func applyPriority() {
        guard let cam = camera else { return }
        let mode = pcPriority ? 2 : 1
        Task.detached { [weak self] in
            let error = Result { try cam.setPriority(mode) }.failureText
            await self?.priorityResult(error)
        }
    }

    private func priorityResult(_ error: String?) {
        show(error.map { "Priority: \($0)" } ?? (pcPriority ? "PC priority" : "Camera priority"), error == nil ? .ok : .warn)
    }

    // MARK: Image pump

    private func startPump(_ cam: XSDKCamera) {
        pumpFlag.isRunning = true
        let flag = pumpFlag
        let thread = Thread { [weak self] in
            var frames = 0
            var fpsStart = Date()
            var lastExposure = Date.distantPast
            var lastLook = Date.distantPast
            var lastCaps = Date.distantPast
            while flag.isRunning {
                let now = Date()
                let refreshCaps = now.timeIntervalSince(lastCaps) > 3
                if now.timeIntervalSince(lastExposure) > 1 {
                    lastExposure = now
                    let look = now.timeIntervalSince(lastLook) > 5
                    if look { lastLook = now }
                    if refreshCaps { lastCaps = now }
                    let snapshot = Self.readControls(cam, look: look, caps: refreshCaps)
                    Task { @MainActor in self?.merge(snapshot) }
                }
                do {
                    guard let image = try cam.nextImage() else {
                        usleep(10_000)
                        continue
                    }
                    if image.kind == .live {
                        frames += 1
                        let elapsed = Date().timeIntervalSince(fpsStart)
                        if elapsed >= 1 {
                            let rate = Double(frames) / elapsed
                            frames = 0
                            fpsStart = Date()
                            Task { @MainActor in self?.fps = rate }
                        }
                        if flag.claimFrame() {
                            let picture = NSImage(data: image.data)
                            Task { @MainActor in
                                self?.frame = picture
                                flag.frameShown()
                            }
                        }
                    } else {
                        let url = Self.save(image)
                        let thumb = image.kind == .jpeg ? NSImage(data: image.data) : nil
                        Task { @MainActor in self?.received(url, image.data.count, thumb) }
                    }
                } catch {
                    if let f = error as? FujiXSDK.Failure, f.isCommunication {
                        Task { @MainActor in self?.connectionLost(error) }
                        return
                    }
                    usleep(100_000)
                }
            }
        }
        thread.name = "fuji.tether.pump"
        thread.qualityOfService = .userInitiated
        pumpThread = thread
        thread.start()
    }

    /// Current values, plus the allowed lists when `caps` is set (nil keeps
    /// the old list: the lists are slower to read and rarely change).
    private nonisolated static func readControls(_ cam: XSDKCamera, look: Bool, caps: Bool) -> [(id: String, value: Int?, options: [Int]?)] {
        XSDKControl.all.filter { look || $0.group == .exposure }.map { control in
            (control.id, try? control.read(cam), (caps || look) ? ((try? control.cap(cam)) ?? []) : nil)
        }
    }

    private func merge(_ snapshot: [(id: String, value: Int?, options: [Int]?)]) {
        for item in snapshot {
            controls[item.id] = ControlState(value: item.value,
                                             options: item.options ?? controls[item.id]?.options ?? [])
        }
    }

    private nonisolated static func save(_ image: (kind: XSDKCamera.ImageKind, name: String, data: Data)) -> URL? {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd_HHmmss_SSS"
        let url = saveFolder.appendingPathComponent("\(f.string(from: Date())).\(image.kind.fileExtension)")
        do { try image.data.write(to: url); return url } catch { return nil }
    }

    private func received(_ url: URL?, _ bytes: Int, _ thumb: NSImage?) {
        isShooting = false
        guard let url else { show("Could not save the picture", .error); return }
        savedCount += 1
        if let thumb { lastShot = thumb }
        note("saved \(url.lastPathComponent) (\(bytes / 1024) KB)")
        show("Saved \(url.lastPathComponent)", .ok)
    }

    // MARK: Actions

    func set(_ control: XSDKControl, to value: Int) {
        guard let cam = camera else { return }
        Task.detached { [weak self] in
            do {
                try control.write(cam, value)
                let now = try? control.read(cam)
                await self?.writeResult(control, wanted: value, now: now, error: nil)
            } catch {
                await self?.writeResult(control, wanted: value, now: nil, error: error.localizedDescription)
            }
        }
    }

    private func writeResult(_ control: XSDKControl, wanted: Int, now: Int?, error: String?) {
        if let error {
            show("\(control.title): \(error)", .warn)
            return
        }
        if let now { controls[control.id]?.value = now }
        if now == wanted {
            show("\(control.title): \(control.label(wanted))", .ok)
        } else {
            show("\(control.title): camera kept \(now.map(control.label) ?? "its value") — check the dial", .warn)
        }
    }

    func shoot() {
        guard let cam = camera, !isShooting else { return }
        isShooting = true
        Task.detached { [weak self] in
            let error = Result { try cam.release() }.failureText
            await self?.shootDone(error)
        }
    }

    private func shootDone(_ error: String?) {
        if let error {
            isShooting = false
            show("Shutter: \(error)", .error)
            return
        }
        // Cleared when the file arrives, or after a while if none does.
        Task {
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            self.isShooting = false
        }
    }

    func autofocus() {
        guard let cam = camera, !isFocusing else { return }
        isFocusing = true
        Task.detached { [weak self] in
            var failure: String?
            var status = 0
            do { status = try cam.halfPress(true) } catch { failure = error.localizedDescription }
            try? await Task.sleep(nanoseconds: 300_000_000)
            _ = try? cam.halfPress(false)
            await self?.focusDone(status, failure)
        }
    }

    private func focusDone(_ status: Int, _ error: String?) {
        isFocusing = false
        if let error { show("AF: \(error)", .warn); return }
        switch status {
        case 3: show("AF failed", .warn)
        default: show("AF done", .ok)
        }
    }

    /// Tap on the picture: move the AF frame there, then focus.
    func focus(atX x: Double, y: Double) {
        guard let cam = camera else { return }
        let (h, v) = FujiHelpers.tapToFujiGrid(xf: x, yf: y)
        Task.detached { [weak self] in
            let error = Result { try cam.setFocusArea(h: Int(h), v: Int(v), size: 3) }.failureText
            await self?.areaDone(error)
        }
    }

    private func areaDone(_ error: String?) {
        if let error { show("AF frame: \(error)", .warn) } else { autofocus() }
    }
}

private extension Result where Failure == Error {
    init(_ body: () throws -> Success) {
        do { self = .success(try body()) } catch { self = .failure(error) }
    }
    var failureText: String? {
        if case .failure(let e) = self { return e.localizedDescription }
        return nil
    }
}

// MARK: - Views

struct TetherView: View {
    @StateObject private var tether = TetherSession()

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            switch tether.phase {
            case .connected(let name):
                TetherShootingView(tether: tether, name: name)
            default:
                TetherConnectView(tether: tether)
            }
            if let banner = tether.banner {
                Text(banner.text)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(Capsule().fill(color(banner.tone)))
                    .padding(.top, 12)
            }
        }
        .frame(minWidth: 860, minHeight: 620)
        // Closing the window ends the session; nothing keeps running behind it.
        .onDisappear { tether.disconnect() }
    }

    private func color(_ tone: NoticeTone) -> Color {
        switch tone {
        case .ok: return Color.green.opacity(0.85)
        case .info: return Color.gray.opacity(0.85)
        case .warn: return Color.orange.opacity(0.9)
        case .error: return Color.red.opacity(0.9)
        }
    }
}

private struct TetherConnectView: View {
    @ObservedObject var tether: TetherSession

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Wireless Tether").font(.title).bold().foregroundStyle(.white)
            VStack(alignment: .leading, spacing: 6) {
                step("1", "On the camera, join the same network as this Mac: NETWORK SETTING ▸ ACCESS POINT SETTING. An iPhone hotspot works.")
                step("2", "Set CONNECTION MODE to WIRELESS TETHER SHOOTING FIXED. The lamp blinks orange when it is ready.")
                step("3", "Connect below. If the camera is not found, enter the IP address the camera shows.")
            }
            HStack {
                TextField("Camera IP (optional)", text: $tether.cameraIP)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)
                switch tether.phase {
                case .searching(let attempt):
                    ProgressView().controlSize(.small)
                    Text("Looking for the camera… (\(attempt))").foregroundStyle(.white.opacity(0.7))
                    Button("Cancel") { tether.cancelSearch() }
                default:
                    Button("Connect") { tether.connect() }
                        .keyboardShortcut(.defaultAction)
                }
            }
            if case .failed(let why) = tether.phase {
                Text(why)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.orange)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(32)
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func step(_ n: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(n).bold().foregroundStyle(.white.opacity(0.6))
            Text(text).foregroundStyle(.white.opacity(0.85)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct TetherShootingView: View {
    @ObservedObject var tether: TetherSession
    let name: String

    private var exposure: [XSDKControl] { XSDKControl.all.filter { $0.group == .exposure } }
    private var look: [XSDKControl] { XSDKControl.all.filter { $0.group == .look } }

    var body: some View {
        VStack(spacing: 6) {
            topBar
            preview
            tileRow(exposure)
            tileRow(look)
            bottomBar
        }
        .padding(.bottom, 8)
    }

    private var topBar: some View {
        HStack {
            Text(name).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(0.8))
            Text(String(format: "%.0f fps", tether.fps)).font(.system(size: 11, design: .monospaced)).foregroundStyle(.white.opacity(0.5))
            Spacer()
            Toggle("PC priority", isOn: $tether.pcPriority)
                .toggleStyle(.checkbox)
                .foregroundStyle(.white.opacity(0.8))
                .help("Lock the camera's controls and drive everything from here")
            Button("Close") { tether.disconnect() }
        }
        .padding(.horizontal, 12).padding(.top, 8)
    }

    private var preview: some View {
        GeometryReader { geo in
            ZStack {
                if let frame = tether.frame {
                    Image(nsImage: frame).resizable().interpolation(.medium).aspectRatio(contentMode: .fit)
                } else {
                    ProgressView().controlSize(.large)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .onTapGesture { point in
                guard let size = tether.frame?.size, size.width > 0 else { return }
                let scale = min(geo.size.width / size.width, geo.size.height / size.height)
                let w = size.width * scale, h = size.height * scale
                let x = (point.x - (geo.size.width - w) / 2) / w
                let y = (point.y - (geo.size.height - h) / 2) / h
                guard (0...1).contains(x), (0...1).contains(y) else { return }
                tether.focus(atX: x, y: y)
            }
        }
    }

    private func tileRow(_ controls: [XSDKControl]) -> some View {
        ScrollView(.horizontal, showsIndicators: true) {
            HStack(spacing: 6) {
                ForEach(controls) { control in
                    TetherTile(control: control, state: tether.controls[control.id]) { tether.set(control, to: $0) }
                }
            }
            .padding(.horizontal, 8)
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 16) {
            Button("Open folder") { NSWorkspace.shared.open(TetherSession.saveFolder) }
            Text("\(tether.savedCount) saved").font(.system(size: 11)).foregroundStyle(.white.opacity(0.6))
            if let shot = tether.lastShot {
                Image(nsImage: shot).resizable().aspectRatio(contentMode: .fit).frame(height: 44).cornerRadius(3)
            }
            Spacer()
            Button("AF") { tether.autofocus() }
                .disabled(tether.isFocusing)
                .keyboardShortcut("f", modifiers: [])
            Button(action: { tether.shoot() }) {
                Circle()
                    .fill(tether.isShooting ? Color.gray : Color.red)
                    .overlay(Circle().stroke(Color.white, lineWidth: 3))
                    .frame(width: 54, height: 54)
            }
            .buttonStyle(.plain)
            .disabled(tether.isShooting)
            .keyboardShortcut(.space, modifiers: [])
            .help("Take a picture (Space)")
            Spacer()
        }
        .padding(.horizontal, 12)
    }
}

private struct TetherTile: View {
    let control: XSDKControl
    let state: TetherSession.ControlState?
    let pick: (Int) -> Void

    private var options: [Int] { state?.options ?? [] }

    var body: some View {
        Menu {
            ForEach(options, id: \.self) { value in
                Button {
                    pick(value)
                } label: {
                    if value == state?.value {
                        Label(control.label(value), systemImage: "checkmark")
                    } else {
                        Text(control.label(value))
                    }
                }
            }
        } label: {
            VStack(spacing: 2) {
                Text(control.title).font(.system(size: 9, weight: .bold)).foregroundStyle(.white.opacity(0.6))
                Text(state?.value.map(control.label) ?? "—")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            .frame(width: 88, height: 44)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(options.count > 1 ? 0.12 : 0.05)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.15), lineWidth: 1))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(options.count < 2)
    }
}
