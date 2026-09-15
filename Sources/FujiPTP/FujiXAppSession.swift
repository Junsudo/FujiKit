import Foundation

/// The camera-as-access-point session — what XApp does after BLE hands over.
///
/// This is NOT the discovery protocol in `FujiWiFiDiscovery`. When the AP is
/// brought up over BLE, the camera does not broadcast or call anyone: it sits
/// on "waiting for connection" until a client dials TCP 192.168.0.1:55740 and
/// speaks. Everything here reproduces libfuji's `wifi-from-bt` path
/// (module.c, fuji.c) byte for byte:
///
///   1. An 82-byte Fuji init packet — protocol version 0x8f53e4f2, a fixed
///      GUID shared by every libfuji client, and the client name in UTF-16LE.
///      The name must be the SAME string registered over BLE.
///   2. After the ack: plain USB-style PTP containers over the TCP stream
///      (libpict's PTP_IP_USB), not standard PTP/IP framing.
///   3. OpenSession with transaction id 1, then the XApp mode negotiation:
///      poll the 0xD212 event list until CameraState 0xDF00 unlocks, read the
///      four version registers, set ClientState 0xDF01 = 20, then the gallery
///      configuration sequence.
public final class FujiXAppSession {

    public struct Reply {
        public let code: UInt16
        public let params: [UInt32]
        public let data: Data?
        public var ok: Bool { code == 0x2001 }
    }

    public struct SetupSummary {
        public var cameraName = ""
        public var cameraState: UInt32 = 0
        public var versions: [(UInt16, Data)] = []
        public var objectCount: UInt32?
        public var handles: [UInt32] = []
        public var skipped: [String] = []
    }

    public var onLog: ((String) -> Void)?
    private func log(_ s: String) { onLog?(s) }

    /// Serializes access to the command socket. Recursive so that a
    /// logically-atomic sequence (mode switch, enterRemoteMode) can wrap
    /// itself in `batch { }` and its inner transacts still lock cleanly.
    /// Without this the 1 Hz keepalive slips between the individual
    /// setProp/getProp calls of a sequence — the camera's late trailing
    /// bytes for one transact get read as the header of the next, and the
    /// stream desyncs (seen as "unexpected container type", "nonsense
    /// container length").
    private let ioLock = NSRecursiveLock()

    /// Runs `body` while holding the command-socket lock. Use around any
    /// multi-step sequence that must not have the keepalive (or another
    /// task) interleave individual transacts.
    public func batch<T>(_ body: () throws -> T) rethrows -> T {
        ioLock.lock()
        defer { ioLock.unlock() }
        return try body()
    }

    private var fd: Int32 = -1
    /// Auxiliary sockets opened by `enterRemoteMode()`. Event socket at 55741
    /// receives async property change notifications; video socket at 55742
    /// carries the JPEG liveview stream. Both only exist after the camera has
    /// been walked through the full REMOTE_MODE setup — InitiateOpenCapture
    /// is what tells the camera to open its side.
    private var eventFd: Int32 = -1
    private var videoFd: Int32 = -1
    /// Transaction id used for InitiateOpenCapture — carried across the
    /// event/video connect so TerminateOpenCapture can match it later.
    private var openCaptureTxid: UInt32 = 0
    /// True while an InitiateOpenCapture is still open. Diagnostic only:
    /// the bootstrap closes its own capture with 0x1018 and the liveview
    /// entry always issues a fresh 0x101C, so nothing reuses an open one.
    public var hasLiveOpenCapture: Bool { openCaptureTxid != 0 }
    /// Object count as last announced by a 0xD222 event on the D212 poll
    /// (the bootstrap drain after DF00=6 always carries one). nil until the
    /// camera has said. 0 means an empty card: refreshGallery then sends no
    /// probe burst at all (2026-09-03: 0x9054 → 0x2009 on an empty card, and
    /// the session died after it).
    public private(set) var lastKnownObjectCount: UInt32?
    /// True once the full remote-mode setup has run and sockets are up.
    public private(set) var remoteModeReady = false
    /// True once any transact has timed out mid-read. Every subsequent
    /// transact short-circuits so the caller doesn't stack up ten-second
    /// per-op timeouts (which reads as a frozen app to the user). Cleared
    /// by `close()`.
    /// Guards the three socket descriptors and the desync/abort flags, so
    /// abortIO() can be called from any thread without ioLock while another
    /// thread is blocked inside a transact. Never held across blocking I/O;
    /// shutdown() is not blocking, so abortIO performs it under the lock and
    /// can never hit a descriptor number that close() freed and connect()
    /// reused. `generation` increments on every connect().
    private let stateLock = NSLock()
    private var _streamDesynced = false
    private var abortRequested = false
    private var generation: UInt64 = 0
    public var streamDesynced: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return _streamDesynced
    }
    private func setDesynced(_ value: Bool) {
        stateLock.lock(); _streamDesynced = value; stateLock.unlock()
    }
    private func currentGeneration() -> UInt64 {
        stateLock.lock(); defer { stateLock.unlock() }
        return generation
    }
    /// True while downloadObject holds the command channel. Read from any
    /// thread; enterRemoteMode refuses instead of queueing behind it.
    private var _transferActive = false
    public var transferActive: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return _transferActive
    }
    private func setTransferActive(_ value: Bool) {
        stateLock.lock(); _transferActive = value; stateLock.unlock()
    }
    /// abortIO() was called since the last connect/close: retry loops
    /// (aux reconnect, post-capture readiness) must stop instead of
    /// burning their budget against a socket that is going away.
    private func isAbortRequested() -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return abortRequested
    }
    /// Why an object transfer should stop between chunks, or nil to keep
    /// going. The caller's flag and a close() in progress both end the pull
    /// cooperatively (stream stays in sync); an abortIO() means the socket
    /// is already gone.
    private func transferStopReason(_ shouldContinue: (() -> Bool)?) -> FujiPTPError? {
        stateLock.lock()
        let (aborted, closingNow) = (abortRequested, closing)
        stateLock.unlock()
        if aborted { return .notConnected }
        if closingNow { return .cancelled }
        if let sc = shouldContinue, !sc() { return .cancelled }
        return nil
    }

    /// Wakes every blocked socket read so an in-flight transaction unwinds
    /// with notConnected, the enclosing batch{} releases ioLock, and every
    /// queued transact fails fast on streamDesynced. SHUT_RD only on the
    /// command socket: the write side stays open so close() can still put
    /// the 8-byte goodbye on the wire. Safe from any thread.
    public func abortIO() {
        stateLock.lock()
        abortRequested = true
        _streamDesynced = true
        let (c, e, v, gen) = (fd, eventFd, videoFd, generation)
        if c >= 0 { shutdown(c, SHUT_RD) }
        if e >= 0 { shutdown(e, SHUT_RDWR) }
        if v >= 0 { shutdown(v, SHUT_RDWR) }
        stateLock.unlock()
        log("abortIO: generation \(gen) — read side shut on cmd=\(c) event=\(e) video=\(v); pending transact will unwind")
    }
    /// Fuji wants the first transaction (OpenSession) numbered 1, not 0.
    private var txid: UInt32 = 1
    /// Read-only view of the next transaction id — for callers that need to
    /// remember a txid before making a call (e.g. InitiateOpenCapture whose
    /// txid is what TerminateOpenCapture wants).
    public var currentTxid: UInt32 { txid }

    public init() {}
    deinit { close() }

    // MARK: - Socket plumbing

    /// Connects with a bounded timeout. Non-blocking connect + poll, then back
    /// to blocking with SO_RCVTIMEO doing per-read timeouts.
    ///
    /// The socket is pinned to `interface` (WiFi) because the camera's subnet
    /// collides with a typical home LAN: both are 192.168.0.x, so with wired
    /// ethernet up the routing table sends 192.168.0.1 to the home router and
    /// the camera never hears from us. IP_BOUND_IF overrides that per-socket.
    public func connect(host: String = "192.168.0.1", port: UInt16 = 55740,
                        interface: String = "en0",
                        timeout: TimeInterval = 3) throws {
        close()
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { throw FujiPTPError.notConnected }

        var ifIndex = if_nametoindex(interface)
        if ifIndex != 0 {
            setsockopt(sock, IPPROTO_IP, IP_BOUND_IF, &ifIndex,
                       socklen_t(MemoryLayout<UInt32>.size))
        }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else {
            Darwin.close(sock); throw FujiPTPError.notConnected
        }

        let flags = fcntl(sock, F_GETFL, 0)
        _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)

        let rc = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 && errno != EINPROGRESS {
            Darwin.close(sock)
            throw FujiPTPError.timeout("TCP connect to \(host):\(port)")
        }
        if rc != 0 {
            var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&pfd, 1, Int32(timeout * 1000))
            var soError: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(sock, SOL_SOCKET, SO_ERROR, &soError, &len)
            guard ready == 1, soError == 0 else {
                Darwin.close(sock)
                throw FujiPTPError.timeout("TCP connect to \(host):\(port)")
            }
        }
        _ = fcntl(sock, F_SETFL, flags)  // back to blocking

        var one: Int32 = 1
        setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        // A send() on a socket the camera has closed (RST/EOF) or that
        // abortIO() shut down would raise SIGPIPE and kill the process;
        // macOS has no MSG_NOSIGNAL, so ask for EPIPE instead.
        var noSigPipe: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        // Bounded send timeout — without it, a camera that stopped reading
        // its side (TCP backpressure) makes send() block forever inside
        // sendAll and freezes close/cancel/any other transact.
        var sndTv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &sndTv,
                   socklen_t(MemoryLayout<timeval>.size))
        stateLock.lock()
        fd = sock
        generation &+= 1
        stateLock.unlock()
        resetSessionState()
        txid = 1
    }

    /// Guard so repeated close() calls (e.g. user clicking the button while
    /// the first close is still in flight) are no-ops instead of stacking
    /// up new transacts on the same socket.
    /// close() bookkeeping, all under stateLock. `closing` makes queued
    /// transacts fail at entry and skips the owed-answer sweep;
    /// `closeInProgress` lets a second close() (⌘Q during a close) wait for
    /// the first to finish instead of returning while CloseSession is still
    /// on the wire.
    private var closing = false
    private var closeInProgress = false
    private let closeCondition = NSCondition()
    private func isClosingNow() -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return closing
    }

    /// Transaction ID of the most recent InitiateOpenCapture (0x101C).
    /// Overwritten by both the bootstrap step 4 and the second call during
    /// switchMode(.liveview). We track the latest so `close()` can send a
    /// matching TerminateOpenCapture (0x1018) before tearing everything down.
    public var lastCaptureTxid: UInt32 = 0
    /// Transaction ids we stopped waiting for. The camera answers them
    /// eventually — measured up to ~66 s late, 37 such answers across the
    /// log — so the socket still owes us those containers. Issuing new
    /// work while they are outstanding is how a slow camera turns into a
    /// desynced session, so they get collected first.
    private var outstandingTxids: Set<UInt32> = []
    /// When each owed id was added; an answer measured up to ~66 s late
    /// (2026-08-24), so an id older than 70 s is written off — a body that
    /// never answers must not tax every later command.
    private var owedSince: [UInt32: Date] = [:]
    private static let owedTTL: TimeInterval = 70
    /// Send the 0x9054 GetExtensionObjectInfo sentinel probe during a
    /// gallery refresh. Off by default: its payload is never used (0x9055
    /// fetches the newest thumb on its own) and on the current card the
    /// body answers it ~10 s late with DATA only, leaving an owed id for
    /// the whole session. Flip on to reproduce the old behaviour.
    public var sendGallerySentinelInfo = false
    /// Last 0xD20C MediaRecord value seen at ownership claim.
    /// 1=RAW+JPEG→SD, 2=RAW, 3=JPEG, 4=OFF (captures go to PC pull queue only).
    public private(set) var lastMediaRecord: Int64?
    /// Raw data phase of the last 0x902B GetDeviceInfo — parseable with
    /// FujiHelpers.parse902B for the camera's authoritative prop set.
    public private(set) var lastDeviceInfoBlob: Data?

    /// Convenience: user-initiated close with the default 6 s budget.
    public func close() {
        close(deadline: nil, releaseOwnership: false)
    }

    /// Closes the session within `deadline` (default now + 6 s), whatever
    /// the command channel is doing.
    ///
    /// Graceful path — the lock is free within 2 s and the stream is not
    /// desynced: under ONE ioLock acquisition, optionally D207 = 1 (only if
    /// the app claimed ownership), one short event drain, TerminateOpenCapture
    /// for the entry txid, CloseSession with no parameters, and the 8-byte
    /// Fuji goodbye. Every step gets a 0.7 s read timeout (or less when the
    /// deadline is closer) and the owed-answer sweep is skipped: nothing is
    /// worth protecting on the way out.
    ///
    /// Abort path — the lock is held by a stalled transfer, or the stream is
    /// already desynced: abortIO() wakes the blocked read (the transact
    /// throws, batch{} releases ioLock), the goodbye is pushed with
    /// MSG_DONTWAIT on the still-open write side, then the descriptors close.
    ///
    /// A second concurrent call waits (up to its own deadline) for the first
    /// to complete. Idempotent once the session is closed.
    public func close(deadline: Date?, releaseOwnership: Bool) {
        let deadline = deadline ?? Date().addingTimeInterval(6)
        let t0 = Date()
        stateLock.lock()
        if closeInProgress {
            stateLock.unlock()
            closeCondition.lock()
            while true {
                stateLock.lock(); let still = closeInProgress; stateLock.unlock()
                if !still { break }
                if !closeCondition.wait(until: deadline) { break }
            }
            closeCondition.unlock()
            log("close: second caller waited \(Int(Date().timeIntervalSince(t0) * 1000))ms for the in-flight close")
            return
        }
        if fd < 0 { stateLock.unlock(); return }
        closeInProgress = true
        closing = true
        let desyncedAtEntry = _streamDesynced
        stateLock.unlock()
        defer {
            stateLock.lock(); closeInProgress = false; stateLock.unlock()
            closeCondition.lock(); closeCondition.broadcast(); closeCondition.unlock()
        }

        func remaining() -> TimeInterval { max(0.2, deadline.timeIntervalSinceNow) }
        func step() -> TimeInterval { min(0.7, remaining()) }

        // 1. Bounded wait for the command channel.
        let lockWait = min(2.0, remaining())
        let gotLock = ioLock.lock(before: Date().addingTimeInterval(lockWait))
        var path = "graceful"
        if !gotLock {
            path = "abort (channel busy \(Int(lockWait * 1000))ms)"
            abortIO()            // the holder's recv returns 0 → transact throws → batch unwinds
            ioLock.lock()        // now free within a few ms
        } else if desyncedAtEntry || streamDesynced {
            path = "abort (stream desynced)"
        }
        defer { ioLock.unlock() }

        let goodbye = Data([0x08, 0x00, 0x00, 0x00, 0xff, 0xff, 0xff, 0xff])
        if path == "graceful" {
            // Match libfuji's ptp_report_error() + fuji_end_liveview() order:
            // drain, TerminateOpenCapture, CloseSession, goodbye. D207 release
            // first, only when the app actually took priority.
            if releaseOwnership {
                do { try setProp16(0xD207, 1, readTimeout: step()); log("close: D207 PriorityMode = 1 (camera) ok") }
                catch { log("close: D207 release failed — \(error.localizedDescription)") }
            }
            if let events = try? pollEvents(readTimeout: min(0.5, remaining())), !events.isEmpty {
                log("close: drained \(events.count) events")
            }
            if lastCaptureTxid != 0 {
                do {
                    _ = try transact(0x1018, params: [lastCaptureTxid], readTimeout: step())
                    log("close: TerminateOpenCapture(txid=\(lastCaptureTxid)) ok")
                } catch {
                    log("close: TerminateOpenCapture failed — \(error.localizedDescription)")
                }
                lastCaptureTxid = 0
            }
            do {
                // PTP CloseSession takes NO parameters; with [1] this body
                // answered 0x2006 ParameterNotSupported on every close and the
                // old log line still said "ok".
                let r = try transact(0x1003, params: [], readTimeout: step())
                log("close: CloseSession → 0x\(String(format: "%04X", r.code))")
            } catch {
                log("close: CloseSession failed — \(error.localizedDescription)")
            }
            do { try sendAll(goodbye); log("close: goodbye packet sent") }
            catch { log("close: goodbye send failed — \(error.localizedDescription)") }
        } else {
            // Abort path: the write side is still open after SHUT_RD, so the
            // goodbye can go out — but never wait on a back-pressured camera.
            stateLock.lock(); let c = fd; stateLock.unlock()
            if c >= 0 {
                let sent = goodbye.withUnsafeBytes { raw in send(c, raw.baseAddress, goodbye.count, MSG_DONTWAIT) }
                log(sent == goodbye.count ? "close: goodbye packet sent (abort path, non-blocking)"
                                          : "close: goodbye not sent on the abort path (send returned \(sent))")
                shutdown(c, SHUT_WR)
            }
        }
        // Aux sockets: shutdown + cancel the drainer before close, exactly
        // like leaving liveview. A bare close() left the drainer blocked in
        // recv() and freed the descriptor number for the next connect() —
        // the zombie then read the NEW command socket (AUDIT 2026-09-03).
        closeLiveviewSockets()
        stateLock.lock()
        let cmdFd = fd
        fd = -1
        stateLock.unlock()
        if cmdFd >= 0 { Darwin.close(cmdFd) }
        resetSessionState()
        log("close: done (\(path)) in \(Int(Date().timeIntervalSince(t0) * 1000))ms")
    }

    /// Everything the next connect() must not inherit: owed answers (txid
    /// restarts at 1, so a stale id would shadow a real one), capture txids,
    /// the desync/abort/closing flags, the remote-mode readiness, and the
    /// last object count. Called at the end of close() and by connect().
    private func resetSessionState() {
        outstandingTxids.removeAll()
        owedSince.removeAll()
        lastCaptureTxid = 0
        openCaptureTxid = 0
        remoteModeReady = false
        lastKnownObjectCount = nil
        stateLock.lock()
        _streamDesynced = false
        abortRequested = false
        closing = false
        stateLock.unlock()
    }

    /// Blocking TCP connect to `port` on the camera, pinned to `interface`.
    /// Returns the fd; caller owns it. Same non-blocking-then-blocking dance
    /// as `connect()`, extracted so aux sockets (55741/55742) can reuse it.
    private func openAuxSocket(host: String, port: UInt16, interface: String,
                               timeout: TimeInterval) throws -> Int32 {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { throw FujiPTPError.notConnected }
        var noSigPipe: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var ifIndex = if_nametoindex(interface)
        if ifIndex != 0 {
            setsockopt(sock, IPPROTO_IP, IP_BOUND_IF, &ifIndex,
                       socklen_t(MemoryLayout<UInt32>.size))
        }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else {
            Darwin.close(sock); throw FujiPTPError.notConnected
        }
        let flags = fcntl(sock, F_GETFL, 0)
        _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
        let rc = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 && errno != EINPROGRESS {
            Darwin.close(sock)
            throw FujiPTPError.timeout("TCP connect to \(host):\(port)")
        }
        if rc != 0 {
            var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&pfd, 1, Int32(timeout * 1000))
            var soError: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(sock, SOL_SOCKET, SO_ERROR, &soError, &len)
            guard ready == 1, soError == 0 else {
                Darwin.close(sock)
                throw FujiPTPError.timeout("TCP connect to \(host):\(port)")
            }
        }
        _ = fcntl(sock, F_SETFL, flags)
        var one: Int32 = 1
        setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        return sock
    }

    /// One recv() up to `maxBytes`, bounded by `timeout` — for the video
    /// socket where frames arrive in whatever size the camera chooses. Returns
    /// an empty Data on timeout so the caller's loop can keep polling for
    /// cancellation without failing hard.
    public func readVideoChunk(maxBytes: Int = 65536,
                               timeout: TimeInterval = 1) throws -> Data {
        guard videoFd >= 0 else { throw FujiPTPError.notConnected }
        var tv = timeval(tv_sec: Int(timeout),
                         tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(videoFd, SOL_SOCKET, SO_RCVTIMEO, &tv,
                   socklen_t(MemoryLayout<timeval>.size))
        var buffer = Data(count: maxBytes)
        let got = buffer.withUnsafeMutableBytes { raw -> Int in
            recv(videoFd, raw.baseAddress, raw.count, 0)
        }
        if got == 0 { throw FujiPTPError.notConnected }
        if got < 0 {
            if errno == EAGAIN || errno == EWOULDBLOCK { return Data() }
            throw FujiPTPError.notConnected
        }
        return buffer.prefix(got)
    }

    /// Closes just the liveview sockets (event 55741 + video 55742) without
    /// tearing down the command channel or the session itself. Used when
    /// leaving liveview so the dedicated reader thread's blocked recv() on
    /// 55742 wakes up (recv returns 0 on socket close) and exits cleanly,
    /// instead of leaking one thread per mode switch.
    public func closeLiveviewSockets() {
        eventDrainerThread?.cancel(); eventDrainerThread = nil
        stateLock.lock()
        let (v, e) = (videoFd, eventFd)
        videoFd = -1
        eventFd = -1
        if v >= 0 { shutdown(v, SHUT_RDWR) }
        if e >= 0 { shutdown(e, SHUT_RDWR) }
        stateLock.unlock()
        if v >= 0 {
            Darwin.close(v)
            log("liveview: 55742 video socket closed (reader will exit)")
        }
        if e >= 0 {
            Darwin.close(e)
            log("liveview: 55741 event socket closed (drainer exits)")
        }
    }

    /// Opens the event (55741) and video (55742) sockets for liveview.
    /// Kept out of xappSetup so that a Recipe/Gallery session doesn't have
    /// dangling sockets whose unread camera output back-pressures the
    /// command channel. Idempotent.
    public func openLiveviewSockets(interface: String = "en0",
                                     host: String = "192.168.0.1") throws {
        // Retry the aux socket connects. On a second liveview entry the
        // camera sometimes takes an extra ~500 ms after InitiateOpenCapture
        // before its 55741/55742 listeners accept — a single 3 s connect
        // attempt can miss that window.
        func openWithRetry(port: UInt16) throws -> Int32 {
            var lastError: Error?
            for attempt in 1...4 {
                if isAbortRequested() { throw FujiPTPError.notConnected }
                do {
                    return try openAuxSocket(host: host, port: port,
                                             interface: interface, timeout: 3)
                } catch {
                    lastError = error
                    log("liveview: aux \(port) connect attempt \(attempt)/4 failed — \(error.localizedDescription)")
                    usleep(400_000)
                }
            }
            throw lastError ?? FujiPTPError.notConnected
        }
        // 55741 event socket is best-effort: measured traffic is ~2 packets
        // per liveview session and we don't parse them (0x90C4 events come
        // via cmd channel). If the camera refuses accept on re-entry
        // (observed on GFX100RF after certain mode churn), proceed with
        // just 55742 — video still works.
        if eventFd < 0 {
            do {
                let e = try openWithRetry(port: 55741)
                stateLock.lock(); eventFd = e; stateLock.unlock()
                log("liveview: event socket 55741 open")
                startEventSocketDrainer()
            } catch {
                log("liveview: 55741 event socket unavailable — proceeding video-only (\(error.localizedDescription))")
            }
        }
        if videoFd < 0 {
            let v = try openWithRetry(port: 55742)
            stateLock.lock(); videoFd = v; stateLock.unlock()
            // 2 MB receive buffer: at 30 fps × ~26 KB the camera fills the
            // default 128 KB in ~0.35 s. If nothing drains the socket in
            // that window the camera's send blocks and its firmware stops
            // answering the COMMAND channel (observed live). The reader
            // thread starts within milliseconds of this call now, but 2 MB
            // buys ~2.5 s of slack for the mode-switch handoff.
            var rcvBuf: Int32 = 2 * 1024 * 1024
            setsockopt(videoFd, SOL_SOCKET, SO_RCVBUF, &rcvBuf,
                       socklen_t(MemoryLayout<Int32>.size))
            log("liveview: video socket 55742 open (2 MB rcvbuf)")
        }
        videoBufferLock.lock()
        videoBuffer.removeAll(keepingCapacity: true)
        videoBufferLock.unlock()
    }

    /// Background thread that continually drains the 55741 event socket.
    /// The camera pushes async event containers there; if we never read
    /// them the kernel buffer fills, TCP window closes, and the whole
    /// camera stalls (the command socket eventually stops answering too).
    /// The bytes are logged but otherwise discarded — we already poll
    /// events via 0xD212 on the command channel.
    private var eventDrainerThread: Thread?
    /// Recent async events seen on the 55741 event socket, newest last.
    /// The capture handshake (malc0mn/hkr): after a bare 0x100E the camera
    /// pushes 0xC004 ObjectAdded then 0xC001 PreviewAvailable here, and only
    /// after 0x9022 drains the preview does 0x400D CaptureComplete fire.
    /// Skip that drain and the shutter LOCKS. The drainer records these so
    /// the shutter can wait on them instead of racing the socket.
    private let eventStoreLock = NSLock()
    private var recentEvents: [(code: UInt16, p1: UInt32, p2: UInt32, at: Date)] = []
    /// Wire layout (malc0mn packets_fuji.go FujiEventPacket, after the 4-byte
    /// length, no PacketType field): u16 DataPhase(=4) | u16 EventCode |
    /// u32 Amount | u32 TransactionID | u32 P1 | u32 P2 | u32 P3.
    private func recordEvent(_ pkt: [UInt8]) {
        guard pkt.count >= 8 else { return }
        let code = UInt16(pkt[2]) | UInt16(pkt[3]) << 8
        func u32(_ i: Int) -> UInt32 {
            guard i + 4 <= pkt.count else { return 0 }
            return UInt32(pkt[i]) | UInt32(pkt[i+1])<<8 | UInt32(pkt[i+2])<<16 | UInt32(pkt[i+3])<<24
        }
        let p1 = u32(12), p2 = u32(16)
        eventStoreLock.lock()
        recentEvents.append((code, p1, p2, Date()))
        if recentEvents.count > 64 { recentEvents.removeFirst(recentEvents.count - 64) }
        eventStoreLock.unlock()
        if code == 0xC004 || code == 0xC001 || code == 0x400D {
            let name = code == 0xC004 ? "ObjectAdded" : (code == 0xC001 ? "PreviewAvailable" : "CaptureComplete")
            log(String(format: "event55741: 0x%04X %@ p1=%u p2=%u", code, name, p1, p2))
        }
    }
    /// Waits up to `timeout` for an event with `code` seen strictly after
    /// `since`. Returns its (p1,p2) or nil.
    func awaitEvent(_ code: UInt16, since: Date, timeout: TimeInterval) -> (p1: UInt32, p2: UInt32)? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            eventStoreLock.lock()
            let hit = recentEvents.last(where: { $0.code == code && $0.at > since })
            eventStoreLock.unlock()
            if let hit { return (hit.p1, hit.p2) }
            Thread.sleep(forTimeInterval: 0.03)
        }
        return nil
    }
    private func startEventSocketDrainer() {
        // Only one drainer per liveview session.
        eventDrainerThread?.cancel()
        let fd = eventFd
        let gen = currentGeneration()
        let onLogLocal = onLog
        let t = Thread { [self] in
            Thread.current.name = "fuji.event.drainer"
            var total = 0
            var packets = 0
            // Read length-prefixed event containers: [u32 len][len-4 body].
            // Parsing (rather than blind recv) lets the shutter await the
            // capture handshake. recvExactly-style loop on the raw fd.
            func readN(_ count: Int) -> [UInt8]? {
                var out = [UInt8](); out.reserveCapacity(count)
                var tmp = [UInt8](repeating: 0, count: count)
                while out.count < count {
                    let want = count - out.count
                    let got = tmp.withUnsafeMutableBytes { recv(fd, $0.baseAddress, want, 0) }
                    if got <= 0 { return nil }
                    out.append(contentsOf: tmp[0..<got])
                }
                return out
            }
            while !Thread.current.isCancelled {
                // A reconnect bumps the generation; a drainer from the old
                // session must never read a descriptor number reused by it.
                if self.currentGeneration() != gen { break }
                guard let lenBytes = readN(4) else { break }
                let len = Int(UInt32(lenBytes[0]) | UInt32(lenBytes[1])<<8 | UInt32(lenBytes[2])<<16 | UInt32(lenBytes[3])<<24)
                guard len >= 8, len < 1 << 20, let body = readN(len - 4) else { break }
                total += len
                packets += 1
                self.recordEvent(body)
                if packets % 50 == 0 {
                    onLogLocal?("event drain: \(packets) packets, \(total) B")
                }
            }
            onLogLocal?("event drainer stopped (\(packets) packets, \(total) B total)")
        }
        t.qualityOfService = .background
        t.start()
        eventDrainerThread = t
    }

    /// Reads exactly `count` bytes from the video socket (or throws on
    /// short read / disconnect). Used by the liveview framing parser.
    public func readVideoExactly(_ count: Int, timeout: TimeInterval = 5) throws -> Data {
        guard videoFd >= 0 else { throw FujiPTPError.notConnected }
        var tv = timeval(tv_sec: Int(timeout),
                         tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(videoFd, SOL_SOCKET, SO_RCVTIMEO, &tv,
                   socklen_t(MemoryLayout<timeval>.size))
        var buf = Data(count: count)
        var got = 0
        try buf.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            while got < count {
                let n = recv(videoFd, raw.baseAddress!.advanced(by: got), count - got, 0)
                if n == 0 { throw FujiPTPError.notConnected }
                if n < 0 {
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        throw FujiPTPError.timeout("video socket read timeout")
                    }
                    throw FujiPTPError.notConnected
                }
                got += n
            }
        }
        return buf
    }

    /// Rolling buffer for the 55742 stream. GFX100RF sends a 14-byte header
    /// followed by JPEG bytes with no length prefix — frame boundaries are
    /// only detectable by scanning for SOI (FF D8) and EOI (FF D9). We keep
    /// leftover bytes here between `readLiveviewFrame` calls.
    ///
    /// Accessed from the liveview Task AND from Session on the main actor
    /// (e.g. openLiveviewSockets called while an old task hasn't yet
    /// observed its cancellation). `videoBufferLock` serialises all access.
    private var videoBuffer = Data()
    private let videoBufferLock = NSLock()

    /// One liveview JPEG off the 55742 socket — the LATEST complete frame
    /// currently in flight. Reads everything the camera has queued (drains
    /// the TCP receive buffer non-blockingly), scans the buffer for all
    /// FF D8...FF D9 pairs, and returns the last one. Earlier queued frames
    /// are discarded on purpose — camera pumps ~30 fps, if our decode is
    /// slower we skip stale frames to keep latency down.
    public func readLiveviewFrame(timeout: TimeInterval = 5) throws -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            // First, drain everything the socket has right now (non-blocking).
            drainVideoNonBlocking()
            if let jpeg = takeLatestJPEG() { return jpeg }
            if Date() > deadline {
                videoBufferLock.lock()
                let count = videoBuffer.count
                videoBufferLock.unlock()
                throw FujiPTPError.timeout("no complete JPEG in \(timeout) s (buffered \(count) B)")
            }
            let chunk = try readVideoChunk(maxBytes: 65536,
                                           timeout: min(0.1, max(0.02, deadline.timeIntervalSinceNow)))
            if !chunk.isEmpty {
                videoBufferLock.lock()
                videoBuffer.append(chunk)
                let overflow = videoBuffer.count > 8 * 1024 * 1024
                if overflow { videoBuffer.removeAll(keepingCapacity: false) }
                videoBufferLock.unlock()
                if overflow { throw FujiPTPError.timeout("video buffer overflow, resetting") }
            }
        }
    }

    /// Reads ONE Fuji liveview packet using its actual on-wire framing:
    ///   [4-byte LE length L][14-byte body header][JPEG FFD8..FFD9]
    /// L includes the 4 length bytes themselves; JPEG starts at offset 18
    /// from packet start (= offset 14 in the body).
    ///
    /// The previous `readLiveviewFrame` scanned an accumulator backward for
    /// FF D8/FF D9. That was O(buffer) per call AND unsound: length-prefix
    /// bytes and body-header bytes contain FF D8/FF D9 by coincidence and
    /// could be picked up as false SOI/EOI, returning a wrong slice.
    /// This reader is O(1) per frame, sound, and — because it's one-recv-loop
    /// per frame with no buffer or lock in the hot path — keeps the socket
    /// drained at wire speed so the camera never queues on its side.
    ///
    /// References (all three impls agree on the framing):
    /// * libgphoto2 camlibs/ptp2/fujiptpip.c:37 — "For JPEG pipe, `<length>
    ///   <data...>` blobs. 14 byte blob in front of the FF D8 start."
    /// * malc0mn/ptp-ip ip/packets_fuji.go:523 — data[18:] is the JPEG.
    /// * petabyt/fudge ndk/module.c:443 — dedicated reader thread.
    public func readLiveviewPacket(timeout: TimeInterval = 5) throws -> Data {
        let hdr = try readVideoExactly(4, timeout: timeout)
        let L = UInt32(hdr[hdr.startIndex])
              | (UInt32(hdr[hdr.startIndex + 1]) << 8)
              | (UInt32(hdr[hdr.startIndex + 2]) << 16)
              | (UInt32(hdr[hdr.startIndex + 3]) << 24)
        guard L >= 18, L < 4_000_000 else {
            throw FujiPTPError.timeout("liveview: bad frame length \(L)")
        }
        let body = try readVideoExactly(Int(L) - 4, timeout: timeout)
        // 14-byte body header, then the JPEG payload for the frame.
        let jpegStart = body.startIndex + 14
        return body.subdata(in: jpegStart..<body.endIndex)
    }

    /// Drains whatever the video socket has queued right now, non-blocking.
    private func drainVideoNonBlocking() {
        guard videoFd >= 0 else { return }
        var tv = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(videoFd, SOL_SOCKET, SO_RCVTIMEO, &tv,
                   socklen_t(MemoryLayout<timeval>.size))
        var buf = [UInt8](repeating: 0, count: 131072)
        while true {
            let n = buf.withUnsafeMutableBytes { p in
                recv(videoFd, p.baseAddress, p.count, 0)
            }
            if n <= 0 { break }
            videoBufferLock.lock()
            videoBuffer.append(buf, count: n)
            let overflow = videoBuffer.count > 8 * 1024 * 1024
            videoBufferLock.unlock()
            if overflow { break }
        }
    }

    /// Locked snapshot + extract. Copies the current buffer into a local
    /// Data (so subsequent socket appends can't shift the bytes under us),
    /// scans it for the latest FF D8...FF D9 pair, and — if found — trims
    /// the shared buffer up through that FF D9.
    private func takeLatestJPEG() -> Data? {
        videoBufferLock.lock()
        let snapshot = videoBuffer
        videoBufferLock.unlock()
        guard snapshot.count >= 4 else { return nil }
        // Walk backward from the end looking for FF D9.
        var eoi: Int? = nil
        var i = snapshot.count - 2
        while i >= 0 {
            if snapshot[snapshot.startIndex + i] == 0xFF,
               snapshot[snapshot.startIndex + i + 1] == 0xD9 { eoi = i; break }
            i -= 1
        }
        guard let end = eoi else { return nil }
        var soi: Int? = nil
        var j = end - 2
        while j >= 0 {
            if snapshot[snapshot.startIndex + j] == 0xFF,
               snapshot[snapshot.startIndex + j + 1] == 0xD8 { soi = j; break }
            j -= 1
        }
        guard let start = soi else { return nil }
        let startAbs = snapshot.startIndex + start
        let endAbs = snapshot.startIndex + end + 2
        let jpeg = snapshot.subdata(in: startAbs..<endAbs)
        // Now trim the shared buffer up through the same EOI. Bytes appended
        // between snapshot and here stay behind for the next call.
        let cutPrefix = end + 2   // count from the snapshot's start
        videoBufferLock.lock()
        if videoBuffer.count >= cutPrefix {
            let removeEnd = videoBuffer.startIndex + cutPrefix
            videoBuffer.removeSubrange(videoBuffer.startIndex..<removeEnd)
        }
        videoBufferLock.unlock()
        return jpeg
    }

    private var currentReadTimeout: TimeInterval = 10

    private func setReadTimeout(_ t: TimeInterval) {
        currentReadTimeout = t
        var tv = timeval(tv_sec: Int(t), tv_usec: Int32((t - floor(t)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private func sendAll(_ data: Data) throws {
        var sent = 0
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            while sent < data.count {
                let n = send(fd, raw.baseAddress!.advanced(by: sent), data.count - sent, 0)
                guard n > 0 else { throw FujiPTPError.notConnected }
                sent += n
            }
        }
    }

    private func recvExactly(_ count: Int) throws -> Data {
        var buffer = Data(count: count)
        var got = 0
        try buffer.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            while got < count {
                let n = recv(fd, raw.baseAddress!.advanced(by: got), count - got, 0)
                if n == 0 { throw FujiPTPError.notConnected }
                if n < 0 {
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        throw FujiPTPError.timeout("camera stopped answering mid-read")
                    }
                    throw FujiPTPError.notConnected
                }
                got += n
            }
        }
        return buffer
    }

    // MARK: - Little-endian helpers

    private static func u16(_ d: Data, _ at: Int) -> UInt16 {
        UInt16(d[d.startIndex + at]) | UInt16(d[d.startIndex + at + 1]) << 8
    }
    private static func u32(_ d: Data, _ at: Int) -> UInt32 {
        var v: UInt32 = 0
        for i in (0..<4).reversed() { v = v << 8 | UInt32(d[d.startIndex + at + i]) }
        return v
    }
    private static func append16(_ d: inout Data, _ v: UInt16) {
        d.append(UInt8(v & 0xFF)); d.append(UInt8(v >> 8))
    }
    private static func append32(_ d: inout Data, _ v: UInt32) {
        for i in 0..<4 { d.append(UInt8((v >> (8 * UInt32(i))) & 0xFF)) }
    }

    // MARK: - Init handshake

    /// Sends the 82-byte Fuji init packet and returns the camera's name.
    ///
    /// `deviceName` must match the name registered over BLE — libfuji uses one
    /// string for both, and the camera may key acceptance on it.
    public func initHandshake(deviceName: String, timeout: TimeInterval = 10) throws -> String {
        ioLock.lock()
        defer { ioLock.unlock() }
        // Byte layout lives in FujiHelpers.fujiInitPacket so the unit tests
        // check the exact same bytes the wire path sends.
        let packet = FujiHelpers.fujiInitPacket(deviceName: deviceName)
        precondition(packet.count == 82)

        setReadTimeout(timeout)
        log("init packet out: \(packet.map { String(format: "%02x", $0) }.joined())")
        try sendAll(packet)

        // Capture whatever the camera says, byte for byte, before interpreting
        // it. The camera's rejection of a non-XApp client is not a PTP/IP packet
        // — it can be an HTTP-ish text body — so a raw dump is the only honest
        // record of what actually came back.
        let lenData = try recvExactly(4)
        let total = Int(Self.u32(lenData, 0))
        log(String(format: "init reply header: %02x %02x %02x %02x (len=%d)",
                   lenData[lenData.startIndex], lenData[lenData.startIndex + 1],
                   lenData[lenData.startIndex + 2], lenData[lenData.startIndex + 3], total))
        guard total >= 8, total < 4096 else {
            // Not a length prefix at all: read whatever else is buffered so the
            // camera's actual (probably textual) message lands in the log.
            var tail = lenData
            setReadTimeout(2)
            if let more = try? recvExactly(min(max(total, 0), 512)) { tail.append(more) }
            let text = String(decoding: tail, as: UTF8.self)
            log("init reply was not a PTP length prefix — raw: \(tail.map { String(format: "%02x", $0) }.joined())")
            log("init reply as text: \(text)")
            throw FujiPTPError.timeout("camera answered with a non-PTP message (see log)")
        }
        let rest = try recvExactly(total - 4)
        log("init reply body: \(rest.map { String(format: "%02x", $0) }.joined())")
        let type = Self.u32(rest, 0)
        if type == 0x5 {  // PTPIP_INIT_FAIL
            throw FujiPTPError.ptpFailed(0xFFFF)
        }
        // Camera name: UTF-16LE at offset 28 of the full packet (= 24 of rest).
        var cameraName = ""
        var at = 24
        while at + 1 < rest.count {
            let unit = Self.u16(rest, at)
            if unit == 0 { break }
            cameraName.append(Character(UnicodeScalar(unit) ?? " "))
            at += 2
        }
        return cameraName
    }

    // MARK: - PTP transactions (USB-style containers over TCP)

    /// Wire-level log sink. EVERY transaction — opcode, params, sent
    /// payload hex, received data hex, response code, duration — goes here.
    /// The app routes it to the session log file (file-only, so the UI log
    /// isn't flooded by the 1 Hz keepalive).
    public var onWireLog: ((String) -> Void)?

    /// Human name for an opcode in the wire log.
    static func opName(_ code: UInt16) -> String {
        switch code {
        case 0x1001: return "GetDeviceInfo"
        case 0x1002: return "OpenSession"
        case 0x1003: return "CloseSession"
        case 0x100E: return "InitiateCapture"
        case 0x1014: return "GetPropDesc"
        case 0x1015: return "GetProp"
        case 0x1016: return "SetProp"
        case 0x1018: return "TerminateOpenCapture"
        case 0x101B: return "GetPartialObject"
        case 0x101C: return "InitiateOpenCapture"
        case 0x9020: return "InitiateMovieCapture"
        case 0x9021: return "TerminateMovieCapture"
        case 0x9022: return "GetCapturePreview"
        case 0x902B: return "FujiGetDeviceInfo"
        case 0x9050: return "GetImageImportFolders"
        case 0x9053: return "GetImageImportDates"
        case 0x9054: return "GetExtensionObjectInfo"
        case 0x9055: return "GetExtensionThumb"
        default: return String(format: "op_%04X", code)
        }
    }

    static func hexDump(_ d: Data, limit: Int = 64) -> String {
        let shown = d.prefix(limit).map { String(format: "%02x", $0) }.joined()
        return d.count > limit ? "\(shown)…(\(d.count)B)" : shown
    }

    /// One full transaction: command container, optional data-out container,
    /// then read containers until the response arrives.
    @discardableResult
    /// Reads any containers left over from transactions we abandoned, so
    /// their late answers cannot be mistaken for the next transaction's.
    private func collectOutstanding() {
        // Write off ids the camera will plainly never answer.
        let expired = outstandingTxids.filter { id in
            (owedSince[id].map { Date().timeIntervalSince($0) } ?? 0) > Self.owedTTL
        }
        if !expired.isEmpty {
            log("transact: writing off unanswered tx=\(expired.sorted().map(String.init).joined(separator: ",")) after \(Int(Self.owedTTL))s")
            for id in expired { outstandingTxids.remove(id); owedSince[id] = nil }
        }
        guard !outstandingTxids.isEmpty else { return }
        // libgphoto2 pattern: look before you sweep. With nothing pending on
        // the socket a sweep would only burn its 0.6 s read timeout — that
        // is exactly the 600 ms every command paid after one lost answer.
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&pfd, 1, 0) > 0 else { return }
        let owed = outstandingTxids
        var collected: [UInt32] = []
        // Short reads only — this is a sweep, not a wait.
        let saved = currentReadTimeout
        setReadTimeout(0.6)
        defer { setReadTimeout(saved) }
        let sweepDeadline = Date().addingTimeInterval(3)
        for _ in 0..<(owed.count * 2 + 2) {
            if Date() > sweepDeadline { break }
            guard let lenBytes = try? recvExactly(4) else { break }
            let length = Int(Self.u32(lenBytes, 0))
            guard length >= 12, length < 64 * 1024 * 1024,
                  let rest = try? recvExactly(length - 4) else { break }
            let rtxid = rest.count >= 8 ? Self.u32(rest, 4) : 0
            if owed.contains(rtxid) {
                collected.append(rtxid)
                outstandingTxids.remove(rtxid)
                owedSince[rtxid] = nil
            }
            if outstandingTxids.isEmpty { break }
        }
        if !collected.isEmpty {
            log("transact: collected late answers for tx=\(collected.map(String.init).joined(separator: ",")) before issuing new work")
        }
        if !outstandingTxids.isEmpty {
            log("transact: still owed answers for tx=\(outstandingTxids.sorted().map(String.init).joined(separator: ","))")
        }
    }

    public func transact(_ code: UInt16, params: [UInt32] = [], dataOut: Data? = nil,
                         readTimeout: TimeInterval = 10) throws -> Reply {
        ioLock.lock()
        defer { ioLock.unlock() }
        if streamDesynced {
            // A lost channel is "not connected", not a timeout: callers
            // (downloads, close, the keepalive) branch on that distinction.
            log("transact: refused 0x\(String(format: "%04X", code)) — session marked desynced, reconnect required")
            throw FujiPTPError.notConnected
        }
        let t0 = Date()
        // Collect anything the camera still owes us from a transaction we
        // gave up on, before adding another one to the queue.
        if !outstandingTxids.isEmpty && !isClosingNow() { collectOutstanding() }
        let id = txid
        txid &+= 1

        // Cmd container's second u16 stays at 1 — libgphoto2 fujiptpip.c
        // leaves the SENDDATA=2 branch commented out and always sends 1.
        // Sending 2 makes the GFX100RF interpret the cmd as a data container
        // (missing command) and reply with the 8-byte goodbye packet
        // 08 00 00 00 ff ff ff ff, tearing down the session.
        var cmd = Data()
        Self.append32(&cmd, UInt32(12 + 4 * params.count))
        Self.append16(&cmd, 1)
        Self.append16(&cmd, code)
        Self.append32(&cmd, id)
        for p in params { Self.append32(&cmd, p) }

        setReadTimeout(readTimeout)
        // Any error out of the send/recv path below leaves the socket in an
        // unknown state — mark the stream desynced so subsequent transacts
        // fail fast instead of each waiting its full readTimeout.
        do {
            try sendAll(cmd)
        } catch {
            setDesynced(true)
            throw error
        }

        if let payload = dataOut {
            var data = Data()
            Self.append32(&data, UInt32(12 + payload.count))
            Self.append16(&data, 2)     // data
            Self.append16(&data, code)
            Self.append32(&data, id)
            data.append(payload)        // ← was missing; header shipped with no bytes → recv hangs forever
            do { try sendAll(data) } catch { setDesynced(true); throw error }
        }

        var dataIn: Data?
        while true {
            // A recv timeout on the first 4 bytes just means the camera hasn't
            // answered this transact — the stream is still clean, next transact
            // can proceed. Only mid-container reads (got > 0 for the body) or
            // an invalid length prefix indicate real desync.
            let lenData: Data
            do { lenData = try recvExactly(4) } catch {
                // EOF, EPIPE, or an abortIO() shutdown: the channel is gone.
                // That is not an owed answer — mark the stream desynced so
                // every queued transact fails at entry, and rethrow as is.
                if case FujiPTPError.notConnected = error {
                    setDesynced(true)
                    onWireLog?(String(format: "wire tx=%u %@ CHANNEL LOST after %dms — %@",
                                      id, Self.opName(code),
                                      Int(Date().timeIntervalSince(t0) * 1000),
                                      error.localizedDescription))
                    throw error
                }
                // A genuine receive timeout: the camera owes us this one. It
                // will answer — measured up to ~66 s late — so remember the id
                // and collect it before the next transaction instead of
                // letting its container be read as somebody else's answer.
                outstandingTxids.insert(id)
                owedSince[id] = Date()
                // If the owed set runs away, the camera is not merely slow —
                // the channel is gone, and a large sweep would itself take
                // tens of seconds. Cap it and mark the stream desynced so
                // every subsequent transact bails immediately; the keepalive
                // then reports the dead channel and the UI drops to a failed
                // state. (Reconnect is manual — nothing here re-runs the
                // BLE→SoftAP handshake.)
                if outstandingTxids.count > 16 {
                    setDesynced(true)
                    log("transact: \(outstandingTxids.count) transactions unanswered — channel desynced; reconnect required")
                    outstandingTxids.removeAll()
                    owedSince.removeAll()
                }
                onWireLog?(String(format: "wire tx=%u %@ TIMEOUT after %dms (still owed) — %@",
                                  id, Self.opName(code),
                                  Int(Date().timeIntervalSince(t0) * 1000),
                                  error.localizedDescription))
                throw error
            }
            let length = Int(Self.u32(lenData, 0))
            // Fuji's orderly-disconnect 'goodbye': an 8-byte packet
            // [08 00 00 00][ff ff ff ff]. It is a clean session close, not
            // a protocol error — recognise it so we don't mark the stream
            // desynced and log it as a failure (camlib lib.c:161-233).
            if length == 8, let body = try? recvExactly(4), Self.u32(body, 0) == 0xFFFF_FFFF {
                setDesynced(true)
                throw FujiPTPError.timeout("camera closed the session (Fuji goodbye) — reconnect")
            }
            guard length >= 12, length < 512 * 1024 * 1024 else {
                setDesynced(true)
                throw FujiPTPError.timeout("nonsense container length \(length)")
            }
            let rest: Data
            do { rest = try recvExactly(length - 4) }
            catch { setDesynced(true); throw error }
            let type = Self.u16(rest, 0)
            let rcode = Self.u16(rest, 2)
            // txid at rest[4..8] — libgphoto2 fujiptpip.c:547 always
            // validates that responses match the outgoing request. A late
            // reply from a previous txid arriving after a timeout would
            // otherwise be accepted as the current one, silently returning
            // stale data.
            let rtxid = rest.count >= 8 ? Self.u32(rest, 4) : 0
            switch type {
            case 2:  // data phase in
                if rtxid != id && rtxid != 0 {
                    // A late DATA container for an owed id is the camera's
                    // whole answer on this body (no RESPONSE ever follows for
                    // 0x9054) — settle the id here or it is swept forever.
                    if outstandingTxids.remove(rtxid) != nil { owedSince[rtxid] = nil }
                    log(String(format: "transact: discarding stale data tx=%u for cmd tx=%u", rtxid, id))
                    continue
                }
                dataIn = rest.count > 8 ? rest.subdata(in: rest.startIndex + 8..<rest.endIndex) : Data()
            case 3:  // response
                if rtxid == id { outstandingTxids.remove(id); owedSince[id] = nil }
                if rtxid != id && rtxid != 0 {
                    if outstandingTxids.remove(rtxid) != nil { owedSince[rtxid] = nil }
                    log(String(format: "transact: discarding stale response 0x%04X tx=%u for cmd tx=%u", rcode, rtxid, id))
                    continue
                }
                var respParams: [UInt32] = []
                var at = 8
                while at + 4 <= rest.count {
                    respParams.append(Self.u32(rest, at)); at += 4
                }
                // Full wire trace: what we asked, what we sent, what we got.
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                var line = String(format: "wire tx=%u %@(", id, Self.opName(code))
                line += params.map { String(format: "0x%X", $0) }.joined(separator: ",")
                line += ")"
                if let payload = dataOut {
                    line += " out[\(Self.hexDump(payload))]"
                }
                line += String(format: " → 0x%04X", rcode)
                if !respParams.isEmpty {
                    line += " p[" + respParams.map { String(format: "0x%X", $0) }.joined(separator: ",") + "]"
                }
                if let din = dataIn {
                    line += " in[\(Self.hexDump(din))]"
                }
                line += " \(ms)ms"
                onWireLog?(line)
                return Reply(code: rcode, params: respParams, data: dataIn)
            case 4:  // stray event on the command socket — log and keep reading
                log(String(format: "stray event container 0x%04X", rcode))
            default:
                throw FujiPTPError.timeout("unexpected container type \(type)")
            }
        }
    }

    private func check(_ reply: Reply, _ what: String) throws {
        guard reply.ok || reply.code == 0x201E else {  // SessionAlreadyOpened is fine
            log(String(format: "%@ → 0x%04X", what, reply.code))
            throw FujiPTPError.ptpFailed(reply.code)
        }
    }

    /// Grants the app ownership of camera property writes so subsequent
    /// SetDevicePropValue calls actually reach the shutter path — not just
    /// the cached "in-remote" state. Confirmed against libgphoto2
    /// config.c:509-524 `camera_prepare_capture`:
    ///   d38c → 1   (PC Mode)
    ///   d207 → 2   (PriorityMode USB — app owns writes)
    /// Without this, Quality/Aspect/tone writes ACK and read back but the
    /// next JPEG does not reflect them. Trade-off: with D207=2 the body's
    /// physical dials/buttons go dead until we write 1 back. Call
    /// releaseAppOwnership() at session close or when returning to gallery
    /// mode to hand controls back.
    public func claimAppOwnership() {
        do { try setProp16(0xD38C, 1, readTimeout: 5); log("app-owns: 0xD38C PC Mode = 1 ok") }
        catch { log("app-owns: 0xD38C write refused — \(error.localizedDescription)") }
        do { try setProp16(0xD207, 2, readTimeout: 5); log("app-owns: 0xD207 PriorityMode = 2 (USB) ok") }
        catch { log("app-owns: 0xD207 write refused — \(error.localizedDescription)") }
        // MediaRecord guard. 0xD20C, values XSDK_MEDIAREC_RAWJPEG=1 /
        // RAW=2 / JPEG=3 / OFF=4 (XAPI.H:2237-2240). In PC-shoot the
        // camera can route captures to the host queue only — with OFF
        // nothing lands on the SD card. Force record-to-card; the app
        // never pulls the image itself.
        do {
            func decode(_ d: Data) -> Int64? {
                if d.count >= 4 { return Int64(d.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian) }
                if d.count >= 2 { return Int64(d.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }.littleEndian) }
                if d.count == 1 { return Int64(d[0]) }
                return nil
            }
            let cur = try getProp(0xD20C, readTimeout: 3)
            let val = decode(cur)
            lastMediaRecord = val
            log("app-owns: 0xD20C MediaRecord reads \(val.map(String.init) ?? "empty") (\(cur.count) B) [1=RAW+JPEG→SD, 4=OFF/PC-only]")
            if val != 1 {
                if cur.count >= 4 {
                    var le = UInt32(1).littleEndian
                    try setProp(0xD20C, payload: Data(bytes: &le, count: 4))
                } else {
                    try setProp16(0xD20C, 1, readTimeout: 3)
                }
                let back = (try? getProp(0xD20C, readTimeout: 3)).flatMap(decode)
                if let back { lastMediaRecord = back }
                log("app-owns: 0xD20C MediaRecord = 1 (record to SD) written, read-back \(back.map(String.init) ?? "empty")")
            }
        } catch { log("app-owns: 0xD20C MediaRecord probe failed — \(error.localizedDescription)") }
    }
    public func releaseAppOwnership() {
        do { try setProp16(0xD207, 1, readTimeout: 3); log("app-owns: 0xD207 PriorityMode = 1 (Camera) ok") }
        catch { log("app-owns: 0xD207 release refused — \(error.localizedDescription)") }
    }

    /// Restores liveview streaming after a capture. gphoto terminates the
    /// open-capture before shooting (library.c:5337-5341) and lazily
    /// re-arms it with a fresh InitiateOpenCapture when the next preview is
    /// requested (library.c:3949-3961). Observed on GFX100RF: after 0x100E
    /// the 55742 stream goes quiet permanently, and a Terminate on the old
    /// txid times out — the capture consumed the context. So: fresh 0x101C,
    /// drain, 50 ms, then fresh aux sockets (camera re-arms its listeners
    /// on each InitiateOpenCapture — hkr re-dials 55742 per stream,
    /// malc0mn closes/reopens per liveview toggle).
    /// Waits for the camera to start answering WRITES again after a
    /// capture, then resumes the stream only if it has not resumed by
    /// itself.
    ///
    /// MEASURED (2026-08-24 13:00 session, to the second):
    ///   13:00:03  capture completes
    ///   13:00:05  GetDevicePropValue drains succeed — reads are fine
    ///   13:00:05  SetDevicePropValue sent … 10 002 ms later it times out
    ///             (a later, harder wedge at 13:01 stalled READS too —
    ///   13:00:15  another GetDevicePropValue drain succeeds
    ///   13:01:52  "discarding stale response 0x2001 tx=597" — the camera
    ///             DID answer those writes, just tens of seconds late
    ///   13:02:04  reader restarted → first frame arrives immediately
    /// So after a frame the camera keeps serving reads while it queues
    /// writes behind the card write, and the video stream comes back on
    /// its own. The old behaviour — tear the reader down and fire four
    /// ten-second ritual attempts into a camera that is busy — is what
    /// turned a two-second pause into a dead session: the late answers
    /// arrived against transactions we had already abandoned, and the
    /// command channel desynced.
    ///
    /// So: keep the reader running, wait for a write to be accepted
    /// again, and only then re-arm — and only if frames really stopped.
    public func waitForCameraReady(budget: TimeInterval = 25) -> Bool {
        // HYPOTHESIS (not yet confirmed on a fresh log): after a capture
        // writes queue for tens of seconds while reads keep answering
        // (measured in the 13:00 session). But a FULL wedge silences reads
        // too (the 13:01 session: tx=597 GetProp itself timed out 10 s),
        // so a write-only probe would just burn the whole budget there.
        // The probe is a harmless re-assertion of the current ClientState,
        // short-timeout, and its late answer is collected by transact()'s
        // outstanding-txid sweep rather than desyncing us. Treat the
        // probe answering (read or write path both go through transact)
        // as the readiness signal.
        let deadline = Date().addingTimeInterval(budget)
        var attempt = 0
        while Date() < deadline {
            if isAbortRequested() {
                log("post-capture: abort requested — giving up the readiness wait")
                return false
            }
            attempt += 1
            do {
                try setProp16(0xDF01, 22, readTimeout: 4)
                log("post-capture: write probe answered on attempt \(attempt) — camera is taking writes again")
                return true
            } catch {
                log("post-capture: write probe \(attempt) still pending — \(error.localizedDescription)")
                Thread.sleep(forTimeInterval: 1.0)
            }
        }
        log("post-capture: camera did not resume taking writes within \(Int(budget))s")
        return false
    }

    /// Degraded-session marker, for suppressing success verdicts — NOT a
    /// pre-fire gate and NOT a predictor.
    ///
    /// Corrected after a second forensics pass: at the only real-capture
    /// wedge 0xD209 read 0x0000 right up until the first write hung, and
    /// 0x3000 only appeared AFTER; separately a write succeeded in 10 ms
    /// WHILE it read 0x3000. So 0x3000 says "this session has degraded at
    /// some point", nothing more. And an empty 0xD212 payload is NOT a
    /// symptom of anything: D212 is a changed-property queue, so in[0000]
    /// just means nothing changed since the last poll — it appeared 1273
    /// times in perfectly healthy sessions. (The previous version of this
    /// check treated that as "busy" and would have refused to fire at a
    /// static scene.)
    public func sessionDegradedMarker() -> String? {
        if let d = try? getProp(0xD209, readTimeout: 2), d.count >= 2 {
            let v = d.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }.littleEndian
            if v == 0x3000 { return String(format: "0xD209 = 0x%04X (session has degraded)", v) }
        }
        return nil
    }

    /// Re-arms the liveview stream after a capture.
    /// frames have actually stopped and the camera is answering writes.
    public func rearmLiveviewAfterCapture(interface: String = "en0") {
        drainEvents("rearm")
        do {
            let df2a = try getProp(0xDF2A)
            if df2a != Data([0x02, 0x00, 0x00, 0x00]) {
                try setProp(0xDF2A, payload: df2a)
            }
            let captureTx = currentTxid
            let r = try transact(0x101C, params: [0, 0], readTimeout: 8)
            log("rearm: DF2A echo + InitiateOpenCapture → 0x\(String(format: "%04X", r.code)) (txid=\(captureTx))")
            if r.ok { lastCaptureTxid = captureTx }
        } catch {
            log("rearm: failed — \(error.localizedDescription)")
        }
        drainEvents("rearm")
    }

    /// Fires the shutter: 0x100E InitiateCapture, then 0x9022
    /// GetCapturePreview. The 0x100E response is read FIRST and its code is
    /// the capture verdict — a refusal throws and 0x9022 is never sent. Only
    /// when no response arrives within `responseWindow` does the X-T1-era
    /// held-response fallback run (0x9022 first, both answers collected by
    /// txid). `transact` isn't shaped for two outstanding transactions, so
    /// the containers are read here directly.
    ///
    /// The JPEG lands on the SD card as of the ObjectAdded event; the
    /// preview payload we drain is a small in-memory image the camera hands
    /// back for the app to show a shot review. Reference:
    /// malc0mn/ptp-ip ip/packets_fuji.go FujiInitiateCapture().
    /// A USB-style PTP container as read off the 55740 command socket.
    private struct Container { let type: UInt16; let code: UInt16; let tx: UInt32; let payload: Data }

    /// Reads one container. With `tolerateIdle`, a receive timeout at the
    /// 4-byte length prefix means nothing arrived yet — the stream is still
    /// clean — and returns nil. Any other failure (timeout mid-container,
    /// nonsense length, socket error) marks the stream desynced and throws.
    private func readContainer(tolerateIdle: Bool) throws -> Container? {
        let lenBytes: Data
        do { lenBytes = try recvExactly(4) }
        catch FujiPTPError.timeout(_) where tolerateIdle { return nil }
        catch { setDesynced(true); throw error }
        let length = Int(Self.u32(lenBytes, 0))
        guard length >= 12, length < 512 * 1024 * 1024 else {
            setDesynced(true)
            throw FujiPTPError.timeout("shutter: bad container length \(length)")
        }
        let rest: Data
        do { rest = try recvExactly(length - 4) }
        catch { setDesynced(true); throw error }
        let payload = rest.count > 8 ? rest.subdata(in: rest.startIndex + 8..<rest.endIndex) : Data()
        return Container(type: Self.u16(rest, 0), code: Self.u16(rest, 2), tx: Self.u32(rest, 4), payload: payload)
    }

    /// - Parameter responseWindow: how long to wait for the 0x100E response
    ///   before assuming the body withholds it until 0x9022 (held-response
    ///   fallback). 1.5 s is well above the ~155 ms round trip seen in every
    ///   logged real capture.
    /// How the shutter is triggered over the command channel.
    ///   .bare            — 0x100E alone, no D208 write. The recipe every
    ///                      logged GFX100RF capture used; app default.
    ///   .d208Shoot       — arm D208 = 0x0304 (SDK Shoot) once, then 0x100E.
    ///   .d208S1ThenShoot — libgphoto2 camera_fuji_capture: D208 = 0x0200
    ///                      (S1/AF) + 0x100E, poll D209 AFStatus while 1
    ///                      (3 = AF failed → cancel with D208 = 0x0004 +
    ///                      0x100E), then D208 = 0x0304 + 0x100E. UNVERIFIED
    ///                      on the GFX100RF; opt-in only.
    public enum ShutterRecipe { case bare, d208Shoot, d208S1ThenShoot }

    /// Compatibility entry: `bareCapture: true` is `.bare`, `false` is `.d208Shoot`.
    public func shutter(readTimeout: TimeInterval = 15, bareCapture: Bool = true,
                        responseWindow: TimeInterval = 1.5) throws -> (jpegBytes: Int, previewBytes: Int) {
        try shutter(readTimeout: readTimeout, recipe: bareCapture ? .bare : .d208Shoot,
                    responseWindow: responseWindow)
    }

    public func shutter(readTimeout: TimeInterval = 15, recipe: ShutterRecipe,
                        responseWindow: TimeInterval = 1.5) throws -> (jpegBytes: Int, previewBytes: Int) {
        ioLock.lock()
        defer { ioLock.unlock() }
        let bareCapture = recipe == .bare
        if streamDesynced {
            throw FujiPTPError.timeout("shutter: session marked desynced")
        }
        setReadTimeout(readTimeout)

        // NO pre-terminate, and no S1 pre-step. Both were added later
        // and both correlate with the shutter dying.
        //
        // REGRESSION EVIDENCE from ~/Library/Logs/FujiWireless/session.log
        // (2026-08-21/22): the original two-transaction capture — bare
        // 0x100E then 0x9022, with the open-capture context left ACTIVE —
        // decremented shots-remaining 0xD229 by exactly one on every
        // press: 920→919 (22:56), →918 (23:28), →917 (00:06), →916
        // (00:41). The D208 arm was added at 00:41 and the shot still
        // worked. Then 0x1018 pre-terminate landed at 06:36 and no shot
        // has been verified to produce a frame since.
        //
        // That matches the protocol reading: 0x101C InitiateOpenCapture
        // is what puts this session into a capture-capable state, and
        // terminating it first throws that state away. gphoto's
        // terminate-before-shoot is a USB-tether idiom; the wireless
        // recipe (hkr/fuji-cam-wifi-tool, malc0mn/ptp-ip) fires with the
        // open capture live. Keep it live here. NOTE: removing the
        // pre-terminate restored FILE WRITES, but NOT full session health
        // — the camera still stops answering the command channel for a
        // while after every successful capture (see waitForCameraReady).
        // "Kept live" fixes the shot, not the post-capture wedge.

        // Pre-write D208 = 0x0304 SDK_Shoot before InitiateCapture.
        // libgphoto2 library.c:5406-5408 does this before every shoot
        // because 0x100E fires WHATEVER action D208 was last set to —
        // and bulb-off (0x000C), MF-drive-stop (0x0006), or a previous
        // cameraaction call could have left D208 armed with something
        // other than shoot. Without this pre-write the shutter behaviour
        // is unpredictable (sometimes no-op, sometimes bulb-cancel, etc).
        // The PROVEN Wi-Fi shutter (malc0mn/ptp-ip + hkr/fuji-cam-wifi-tool,
        // two independent SoftAP implementations that agree byte-for-byte)
        // sends a BARE 0x100E with a single param 0 and NO 0xD208 — then
        // consumes 0xC004 ObjectAdded and 0xC001 PreviewAvailable on the
        // event socket BEFORE 0x9022, and 0x400D CaptureComplete after.
        // Skipping that handshake is documented to LOCK the shutter, which
        // fits our "0xD229 decrements only sometimes". Verified on pre-XApp
        // bodies; UNVERIFIED on GFX100RF, so the event waits log-and-proceed
        // rather than hard-fail. bareCapture=false keeps the old D208 path
        // for A/B comparison.
        switch recipe {
        case .bare:
            log("shutter: bare 0x100E path (no D208) — the recipe every logged GFX100RF capture used")
        case .d208Shoot:
            try armD208Verified(0x0304, "SDK_Shoot")
        case .d208S1ThenShoot:
            // libgphoto2 camera_fuji_capture (camlibs/ptp2/library.c:5378-5411),
            // reproduced byte-for-byte by yabadabu/mini_fuji on an X-T2 over
            // Wi-Fi. UNVERIFIED on the GFX100RF — opt-in only.
            try armD208Verified(0x0200, "ShootS1 (AF)")
            let s1 = try transact(0x100E, params: [0, 0], readTimeout: 5)
            try check(s1, "InitiateCapture (S1)")
            let afDeadline = Date().addingTimeInterval(5)
            var af = afStatus()
            while af == 1, Date() < afDeadline {
                Thread.sleep(forTimeInterval: 0.05)
                af = afStatus()
            }
            log("shutter: D209 AFStatus = \(af.map(String.init) ?? "unreadable") after S1")
            if af == 3 {
                log("shutter: AF FAILED (D209 = 3) — cancelling S1 with D208 = 0x0004 + 0x100E, not shooting")
                try? armD208Verified(0x0004, "CancelS1")
                _ = try? transact(0x100E, params: [0, 0], readTimeout: 5)
                throw FujiPTPError.timeout("AF failed (D209 = 3) — S1 cancelled, shutter not released")
            }
            try armD208Verified(0x0304, "ShootS2toS0")
        }

        let fireStart = Date()
        // 0x100E InitiateCapture with TWO params (StorageID, ObjectFormatCode),
        // both 0 = camera default store / any format.
        //
        // This is what XApp's OWN native library does: FTL_PTP_InitiateCapture
        // "sends opcode 0x100E with StorageID + ObjectFormatCode parameters"
        // (androidok/Frameport, Ghidra decompile of libFTLPTPIP.so:3499-3563 —
        // the actual Fujifilm implementation for XApp-era bodies like ours).
        // hkr/fuji-cam-wifi-tool agrees: it sends 0x100e with an 8-byte zero
        // payload, which is the same two zero params on the wire.
        // malc0mn/ptp-ip is the ONE outlier that sends a single param; an
        // earlier pass here followed it, which was a regression for an XApp
        // body. No source writes 0xD208 before the fire.
        let captureTx = txid; txid &+= 1
        var cmd1 = Data()
        Self.append32(&cmd1, UInt32(12 + 8))
        Self.append16(&cmd1, 1)
        Self.append16(&cmd1, 0x100E)
        Self.append32(&cmd1, captureTx)
        Self.append32(&cmd1, 0)   // StorageID = 0 (camera-chosen store = SD card)
        Self.append32(&cmd1, 0)   // ObjectFormatCode = 0 (any)
        do { try sendAll(cmd1) } catch { setDesynced(true); throw error }
        log("shutter: sent 0x100E InitiateCapture (txid=\(captureTx), StorageID=0, ObjectFormatCode=0)")

        var captureResp: UInt16?
        var previewResp: UInt16?
        var previewTx: UInt32 = 0
        var previewData = Data()
        func absorb(_ c: Container) {
            switch c.type {
            case 2:  // data phase
                if c.tx == previewTx { previewData.append(c.payload) }
                log("shutter: data tx=\(c.tx) code=0x\(String(format: "%04X", c.code)) (\(c.payload.count) B)")
            case 3:  // response
                log(String(format: "shutter: resp 0x%04X tx=%u", c.code, c.tx))
                if c.tx == captureTx { captureResp = c.code }
                if c.tx == previewTx { previewResp = c.code }
            case 4:  // event on cmd socket
                log(String(format: "shutter: event 0x%04X tx=%u", c.code, c.tx))
            default:
                log("shutter: unexpected container type \(c.type)")
            }
        }

        // READ THE 0x100E RESPONSE FIRST. Every implementation that looked
        // awaits it (hkr fuji_message, ptp-ip's misnamed IgnoreResponse,
        // libgphoto2 ptp_transaction, mini_fuji, nongxl) — the response code
        // is the capture verdict, and a refused capture must not be followed
        // by 0x9022. The one open question is whether THIS body withholds the
        // response until 0x9022 arrives (the X-T1 reading in malc0mn/ptp-ip);
        // the session logs cannot distinguish that because the old reader
        // only started after 0x9022 went out. So: wait `responseWindow` for
        // the response, and only if nothing arrives fall back to sending
        // 0x9022 first and collecting both answers by txid. The log says
        // which path ran, so the next real-camera session settles it.
        let responseDeadline = Date().addingTimeInterval(responseWindow)
        while captureResp == nil {
            let remaining = responseDeadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            setReadTimeout(max(0.05, remaining))
            guard let c = try readContainer(tolerateIdle: true) else { break }
            absorb(c)
        }
        setReadTimeout(readTimeout)
        var heldResponseFallback = false
        if let rc = captureResp {
            log(String(format: "shutter: 0x100E → 0x%04X after %dms (response read before any further command)",
                       rc, Int(Date().timeIntervalSince(fireStart) * 1000)))
            guard rc == 0x2001 else {
                // The response was read in full, so the stream is in sync —
                // no desync flag. Just refuse to continue the sequence.
                log(String(format: "shutter: capture REFUSED 0x%04X — not sending 0x9022", rc))
                throw FujiPTPError.ptpFailed(rc)
            }
        } else {
            heldResponseFallback = true
            log("shutter: 0x100E response not seen in \(responseWindow)s — held-response fallback (0x9022 goes out first, both answers collected by txid)")
        }

        if bareCapture && !heldResponseFallback {
            // The X-T1-era event handshake (0xC004 ObjectAdded, 0xC001
            // PreviewAvailable). Real modern bodies advertise only 0xC006
            // (libgphoto2 cameras/fuji-xt4.txt), so these are an observation,
            // not a requirement: one short window for both, log what came,
            // and move on. Serialising two 4 s waits cost 8 s per shot on a
            // body that never sends them.
            let evDeadline = Date().addingTimeInterval(1.5)
            if let e = awaitEvent(0xC004, since: fireStart, timeout: max(0, evDeadline.timeIntervalSinceNow)) {
                log("shutter: got 0xC004 ObjectAdded (p1=\(e.p1))")
            }
            if let e = awaitEvent(0xC001, since: fireStart, timeout: max(0, evDeadline.timeIntervalSinceNow)) {
                log("shutter: got 0xC001 PreviewAvailable — preview size \(e.p2) B")
            } else {
                log("shutter: no X-T1-era capture events (0xC004/0xC001) within 1.5s — expected on a body that advertises 0xC006 only")
            }
        } else if !bareCapture && !heldResponseFallback {
            usleep(150_000)
        }

        // 0x9022 GetCapturePreview, no params. Camera answers with a data
        // phase carrying the preview JPEG plus a normal response.
        previewTx = txid; txid &+= 1
        var cmd2 = Data()
        Self.append32(&cmd2, UInt32(12))
        Self.append16(&cmd2, 1)
        Self.append16(&cmd2, 0x9022)
        Self.append32(&cmd2, previewTx)
        do { try sendAll(cmd2) } catch { setDesynced(true); throw error }
        log("shutter: sent 0x9022 GetCapturePreview (txid=\(previewTx))")

        // Collect the remaining answers by txid: the preview, plus the
        // capture response if it was withheld. A timeout here is a real
        // fault (the camera owes us an answer) and desyncs the stream.
        while captureResp == nil || previewResp == nil {
            // tolerateIdle: false — an idle timeout here throws (and desyncs).
            if let c = try readContainer(tolerateIdle: false) { absorb(c) }
        }
        if heldResponseFallback, let rc = captureResp, rc != 0x2001 {
            log(String(format: "shutter: capture REFUSED 0x%04X (response arrived only after 0x9022)", rc))
            throw FujiPTPError.ptpFailed(rc)
        }
        if let pr = previewResp, pr != 0x2001 {
            log(String(format: "shutter: 0x9022 → 0x%04X — capture verdict unchanged, no preview", pr))
            previewData.removeAll()
        }
        log("shutter: complete — capture=0x\(String(format: "%04X", captureResp!)), preview=0x\(String(format: "%04X", previewResp!)), \(previewData.count) B preview\(heldResponseFallback ? " [held-response fallback]" : "")")

        if bareCapture {
            // After the preview buffer is drained, the proven recipe expects
            // 0x400D CaptureComplete — that is the signal the frame is
            // finalized and a new capture may follow. Its absence is the
            // fingerprint of a locked shutter.
            if awaitEvent(0x400D, since: fireStart, timeout: 1.0) != nil {
                log("shutter: got 0x400D CaptureComplete — frame finalized")
            } else {
                log("shutter: no 0x400D CaptureComplete within 1.0s — its absence is expected on this body, not diagnostic")
            }
        }

        // DRAIN THE PREVIEW BUFFER BEFORE RETURNING.
        //
        // 0x9022 is not optional bookkeeping: the camera holds a capture
        // pending until the preview it produced has been collected. When
        // the first 0x9022 comes back empty the frame is simply not ready
        // yet — and if we walk away at that point the camera is left with
        // an undrained buffer. Measured consequence: the post-capture
        // re-arm then fails four times with "camera stopped answering
        // mid-read" and the whole session ends in 0x2002 SessionNotOpen.
        // The tell was a 0 B preview on one shot and 6596 B on the NEXT
        // one — we were collecting the previous frame's preview each time,
        // always one behind, always leaving one undrained.
        if previewData.isEmpty && previewResp == 0x2001 {
            for attempt in 1...6 {
                Thread.sleep(forTimeInterval: 0.25)
                guard let r = try? transact(0x9022, params: [], readTimeout: 5) else {
                    log("shutter: preview drain \(attempt)/6 — no answer")
                    continue
                }
                let n = r.data?.count ?? 0
                log("shutter: preview drain \(attempt)/6 → 0x\(String(format: "%04X", r.code)), \(n) B")
                if n > 0, let d = r.data {
                    previewData = d
                    break
                }
            }
            if previewData.isEmpty {
                log("shutter: preview never arrived — the camera may still be holding a pending capture, so the stream re-arm can fail")
            }
        }
        // The 0x9022 response carries an 8-byte header before the JPEG
        // (hkr/fuji-cam-wifi-tool commands.cpp:425-437 skips exactly 8 bytes;
        // Frameport master-constants.md:82 and transfer-liveview.md:130 say the
        // same). Detect it by the JPEG SOI marker rather than skipping blind.
        if previewData.count > 10 {
            let soi: (UInt8, UInt8) = (0xFF, 0xD8)
            if !(previewData[previewData.startIndex] == soi.0
                 && previewData[previewData.startIndex + 1] == soi.1),
               previewData[previewData.startIndex + 8] == soi.0,
               previewData[previewData.startIndex + 9] == soi.1 {
                log("shutter: stripping 8-byte preview header (JPEG SOI at offset 8)")
                previewData = previewData.dropFirst(8)
            }
        }
        onShutterPreview?(previewData)
        return (jpegBytes: 0, previewBytes: previewData.count)
    }

    /// Called with the raw preview JPEG bytes from the last successful
    /// shutter — lets the app pop up a review panel without another read.
    public var onShutterPreview: ((Data) -> Void)?

    /// Writes the Fuji cameraaction register (0xD208, uint16). Every value
    /// is an atomic action, not a persistent state:
    ///   0x0304 SHOOT       — S2 full press to release
    ///   0x0200 AF          — S1 half press (AF trigger, hold until stop)
    ///   0x0004 CANCEL S1   — release the AF trigger
    ///   0x0500 BULB ON     — open the shutter for a bulb exposure
    ///   0x000C BULB OFF    — close the shutter, ending a bulb exposure
    ///   0xA000 MF start / 0x0006 MF stop — continuous MF drive
    ///   0x9300 AF start / 0x0005 AF stop — continuous AF drive
    /// Sourced from libgphoto2 config.c fuji_action[] table.
    /// Writes D208 and verifies the read-back. On this body D208 writes can
    /// be ACKed and dropped (see cameraAction), and 0x100E executes whatever
    /// was armed LAST — so an unverified arm must never be fired.
    private func armD208Verified(_ code: UInt16, _ name: String) throws {
        try writeD208(code, String(format: "D208 = 0x%04X %@", code, name))
        let back = try? getProp(0xD208, readTimeout: 2)
        let armed: UInt16? = (back?.count ?? 0) >= 2
            ? back!.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }.littleEndian
            : nil
        guard armed == code else {
            let seen = armed.map { String(format: "0x%04X", $0) } ?? "empty"
            log(String(format: "shutter: D208 = 0x%04X %@ did NOT land (read-back %@) — refusing to fire", code, name, seen))
            throw FujiPTPError.timeout(String(format: "D208 arm 0x%04X (%@) could not be verified on this session", code, name))
        }
        log(String(format: "shutter: armed D208 = 0x%04X %@ (verified)", code, name))
    }

    /// D209 AFStatus as a u16, nil when unreadable. libgphoto2 polls while
    /// it reads 1 and treats 3 as AF failure; the GFX100 II dump also shows
    /// 4 with an empty enumeration, so unknown values are not failures.
    private func afStatus() -> UInt16? {
        guard let d = try? getProp(0xD209, readTimeout: 2), d.count >= 2 else { return nil }
        return d.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }.littleEndian
    }

    /// Raw D208 write (two-packet 0x1016), no read-back.
    private func writeD208(_ code: UInt16, _ what: String) throws {
        var payload = Data()
        var le = code.littleEndian
        payload.append(Data(bytes: &le, count: 2))
        let reply = try transact(0x1016, params: [UInt32(0xD208)], dataOut: payload, readTimeout: 3)
        try check(reply, what)
    }

    public func cameraAction(_ code: UInt16, fire: Bool = true) throws {
        guard fire else {
            // Caller pairs this arm with its own 0x100E (bulb sequence).
            try writeD208(code, String(format: "cameraaction 0x%04X", code))
            log(String(format: "action: 0xD208 = 0x%04X (armed, unverified)", code))
            return
        }
        // DANGER, MEASURED: 0x100E executes whatever value 0xD208 currently
        // holds. 0xD208 is not in this camera's advertised property set, so
        // its writes are ACKed and dropped — which leaves the LAST value
        // that did take, i.e. 0x0304 SDK_Shoot from the previous capture.
        // Firing 0x100E after a dropped arm therefore TAKES A PICTURE
        // instead of performing the requested action. That is exactly what
        // happened when AF-L took a frame. So: verify the arm actually
        // landed before firing, and refuse to fire when it cannot be
        // verified.
        try armD208Verified(code, String(format: "cameraaction 0x%04X", code))
        let cap = try transact(0x100E, params: [0, 0], readTimeout: 5)
        try check(cap, "InitiateCapture (fire cameraaction)")
        log(String(format: "action: 0x100E fired action 0x%04X", code))
    }

    /// Bulb exposure. Sets shutter to bulb sentinel
    /// half-presses AF, waits for AF lock, opens bulb, holds for `seconds`,
    /// closes bulb. Requires camera in Manual (M) shooting mode.
    public func bulb(seconds: Double) throws {
        log("bulb: starting \(seconds)s exposure")
        // 1. Shutter sentinel.
        var bulbPayload = Data()
        var lo = UInt32(0xFFFFFFFF).littleEndian
        bulbPayload.append(Data(bytes: &lo, count: 4))
        _ = try? transact(0x1016, params: [UInt32(0x500D)], dataOut: bulbPayload, readTimeout: 3)
        // 2. AF half-press. Bulb sequence pairs each D208 arm with its OWN
        // InitiateCapture below, so cameraAction here must not auto-fire.
        try cameraAction(0x0200, fire: false)
        _ = try transact(0x100E, params: [0, 0], readTimeout: 5)
        // 3. Poll AF status until not busy (max 3 s).
        let afDeadline = Date().addingTimeInterval(3)
        while Date() < afDeadline {
            if let d = try? getProp(0xD209, readTimeout: 1), d.count >= 2 {
                let s = d.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }.littleEndian
                log("bulb: AF status \(s)")
                if s != 1 { break }
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        // 4. Bulb ON.
        try cameraAction(0x0500, fire: false)
        _ = try transact(0x100E, params: [0, 0], readTimeout: 5)
        log("bulb: shutter open, sleeping \(seconds)s")
        Thread.sleep(forTimeInterval: seconds)
        // 5. Bulb OFF.
        try cameraAction(0x000C, fire: false)
        _ = try transact(0x100E, params: [0, 0], readTimeout: 5)
        log("bulb: shutter closed, exposure complete")
    }

    /// Writes the AF box position + size. `h` in -3..3 (left..right at
    /// camera-upright orientation), `v` in -3..3 (bottom..top), `size` in
    /// 1..5. Wire format is Fuji's SDK_FocusArea struct: three signed
    /// int32s, little-endian, 12 bytes total. Written to 0xD395 FocusArea4
    /// (the GFX-class writer) — 0xD347 FocusPoint is the read-back code.
    public func setFocusArea(h: Int32, v: Int32, size: Int32) throws {
        // Verified against libgphoto2 ptp2/config.c:3595 + gphoto-devel
        // mailing list dump of a real GFX100 II: the payload is a PTP
        // string of the ASCII form "h,v,size" — NOT three raw int32s.
        // libgphoto2 sends it via ptp_setdevicepropvalue(..., PTP_DTC_STR)
        // which serializes as: uint8 count-of-utf16-units-including-NUL,
        // then UTF-16LE bytes, then 00 00 terminator.
        // My earlier 12-byte int32 encoding was silently dropped by the
        // camera — response 0x2001 but no AF box movement.
        let ascii = "\(h),\(v),\(size)"
        var utf16 = Data()
        for unit in ascii.utf16 {
            var le = unit.littleEndian
            utf16.append(Data(bytes: &le, count: 2))
        }
        // NUL terminator.
        utf16.append(contentsOf: [0x00, 0x00])
        var payload = Data()
        // count = UTF-16 units incl NUL = utf16.count/2
        payload.append(UInt8(utf16.count / 2))
        payload.append(utf16)
        let reply = try transact(0x1016, params: [UInt32(0xD395)], dataOut: payload, readTimeout: 3)
        try check(reply, String(format: "SetFocusArea h=%d v=%d size=%d", h, v, size))
        log("focus: 0xD395 set '\(ascii)' (\(payload.count) B PTP STR)")
    }

    /// Moves the AF frame through 0xD17C, the property this body advertises
    /// as writable (0xD395 FocusArea4 is ACKed and dropped over XApp Wi-Fi).
    /// Reads the current value, keeps its upper 16 bits, writes col/row,
    /// reads back; throws when the read-back does not carry the new value.
    /// Returns the value the camera holds afterwards.
    @discardableResult
    public func setAFPointD17C(col: Int, row: Int, order: FujiHelpers.AFPointOrder) throws -> UInt32 {
        return try batch {
            func u32(_ d: Data) -> UInt32? {
                d.count >= 4 ? d.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian : nil
            }
            guard let current = u32(try getProp(0xD17C, readTimeout: 3)) else {
                throw FujiPTPError.timeout("0xD17C unreadable before the write")
            }
            let target = FujiHelpers.packAFPoint(current: current, col: col, row: row, order: order)
            var le = target.littleEndian
            try setProp(0xD17C, payload: Data(bytes: &le, count: 4), readTimeout: 3)
            guard let now = u32(try getProp(0xD17C, readTimeout: 3)) else {
                throw FujiPTPError.timeout("0xD17C read-back empty after the write")
            }
            log(String(format: "focus: 0xD17C 0x%08X → wrote 0x%08X → read back 0x%08X", current, target, now))
            guard now == target else {
                throw FujiPTPError.timeout(String(format: "0xD17C did not take: wanted 0x%08X, camera holds 0x%08X", target, now))
            }
            return now
        }
    }

    /// Moves manual focus by `delta` pulses.
    ///
    /// CORRECTED (Fujifilm SDK teardown, verified in FF0022API): 0xD171 is
    /// FocusPos — an INT16 ABSOLUTE pulse position, two bytes signed. It is
    /// NOT a relative-delta property. Every drive we sent before was a
    /// four-byte relative write: wrong width and wrong meaning, which is
    /// why nothing ever moved. Relative motion = read, add, write back.
    ///
    /// The descriptor's enum, when the camera fills it in, is
    /// [INF, MOD, overSearchINF, overSearchMOD, depthCap, minDriveStep] —
    /// a real GFX100 II reported [-40, 22177, 528, 528, 54, 3], so travel
    /// is ~22 000 pulses and the smallest honoured step is 3. In AF modes
    /// the same descriptor collapses to all zeros, which is the camera
    /// saying focus is not user-drivable at that moment.
    @discardableResult
    public func mfDrive(delta: Int16) throws -> (from: Int64?, to: Int64?) {
        guard let current = focusPosition() else {
            log("MF: 0xD171 unreadable — the camera is not offering focus position right now")
            throw FujiPTPError.timeout("focus position unavailable")
        }
        let target = Int64(Int16(clamping: current + Int64(delta)))
        var le = Int16(clamping: target).littleEndian
        let payload = Data(bytes: &le, count: 2)
        let reply = try transact(0x1016, params: [UInt32(0xD171)], dataOut: payload, readTimeout: 3)
        try check(reply, String(format: "FocusPos %d -> %d", current, target))
        Thread.sleep(forTimeInterval: 0.6)
        let now = focusPosition()
        log("MF: 0xD171 \(current) -> wrote \(target) -> now \(now.map(String.init) ?? "unreadable")"
            + (now == current ? "  (did not move)" : ""))
        return (current, now)
    }

    /// Current absolute focus pulse position, or nil when the camera is not
    /// offering it.
    public func focusPosition() -> Int64? {
        guard let d = try? getProp(0xD171, readTimeout: 2), d.count >= 2 else { return nil }
        return Int64(Int16(bitPattern: d.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }.littleEndian))
    }

    /// Reads the focus-position descriptor. Six values means the camera is
    /// offering focus control; all zeros means it is not.
    @discardableResult
    public func focusRange() -> [Int64] {
        guard let r = try? transact(0x1014, params: [UInt32(0xD171)], readTimeout: 3),
              let d = r.data, !d.isEmpty else {
            log("MF: 0xD171 descriptor empty — focus not offered in this state")
            return []
        }
        let pv = FujiPTPClient.parsePropDesc(d, code: 0xD171, name: "FocusPos")
        log("MF: 0xD171 desc dt=\(pv.dataType) current=\(pv.current) caps=\(pv.allowed)")
        return pv.allowed
    }

    /// Runs the focus motor continuously until `stopFocusDrive()`.
    ///
    /// Wire form from Fujifilm's own CCameraCommandFocusOperation:
    ///   START = SetDevicePropValue(0xD1BA), UINT32 = (direction << 8) | speed
    ///           direction NEAR = 0, FAR = 1; speed index 1...8
    ///   STOP  = SetDevicePropValue(0xD1BB), UINT16 = 1
    /// There is no step size — travel is however long the motor runs, so a
    /// START without its STOP drives the lens to the mechanical end. Always
    /// pair them; `focusDrivePulse` does that for you.
    public func startFocusDrive(far: Bool, speed: Int = 4) throws {
        let value = UInt32((far ? 1 : 0) << 8 | max(1, min(8, speed)))
        var le = value.littleEndian
        let reply = try transact(0x1016, params: [UInt32(0xD1BA)],
                                 dataOut: Data(bytes: &le, count: 4), readTimeout: 3)
        try check(reply, String(format: "focus drive start 0x%08X", value))
        log(String(format: "MF: 0xD1BA start %@ speed %d (0x%08X)", far ? "FAR" : "NEAR", speed, value))
    }

    public func stopFocusDrive() {
        do {
            var le = UInt16(1).littleEndian
            let reply = try transact(0x1016, params: [UInt32(0xD1BB)],
                                     dataOut: Data(bytes: &le, count: 2), readTimeout: 3)
            log("MF: 0xD1BB stop -> 0x\(String(format: "%04X", reply.code))")
        } catch {
            log("MF: 0xD1BB stop FAILED — \(error.localizedDescription) — the lens may still be driving")
        }
    }

    /// Start, hold, stop — with the stop guaranteed even on a throw.
    public func focusDrivePulse(far: Bool, speed: Int = 4, milliseconds: Int = 300) throws {
        let before = focusPosition()
        do {
            try startFocusDrive(far: far, speed: speed)
        } catch {
            stopFocusDrive()
            throw error
        }
        Thread.sleep(forTimeInterval: Double(milliseconds) / 1000.0)
        stopFocusDrive()
        Thread.sleep(forTimeInterval: 0.4)
        let after = focusPosition()
        log("MF: pulse \(far ? "FAR" : "NEAR") \(milliseconds) ms — position \(before.map(String.init) ?? "?") -> \(after.map(String.init) ?? "?")")
    }

    /// Fuji movie start/stop — opcodes 0x9020 InitiateMovieCapture and
    /// 0x9021 TerminateMovieCapture. Camera must already be in a movie-
    /// capable ClientState; XApp liveview (22) works on GFX bodies.
    /// Half-shutter press over Wi-Fi — 0x9026 LockS1Lock.
    ///
    /// XApp's own native library takes exactly ONE uint32 parameter here, an
    /// AFArea (androidok/Frameport, Ghidra decompile of libFTLPTPIP.so:7319-7357
    /// "Half-shutter press simulation. Single AFArea uint32 parameter").
    /// libfuji names the same opcode LockS1Lock (lib/fujiptp.h:379-395), and
    /// hkr/fuji-cam-wifi-tool calls it `focus_point`. This is the Wi-Fi
    /// half-press; it does not need BLE.
    ///
    /// Always pair with `unlockS1()` — leaving S1 locked holds AF/AE on the body.
    @discardableResult
    public func lockS1(afArea: UInt32 = 0) throws -> UInt16 {
        let reply = try transact(0x9026, params: [afArea], readTimeout: 5)
        log("halfpress: 0x9026 LockS1Lock(afArea=0x\(String(format: "%08X", afArea))) -> 0x\(String(format: "%04X", reply.code))")
        return reply.code
    }

    /// Half-shutter release — 0x9027 UnlockS1Lock.
    /// XApp sends five zero parameter slots (libFTLPTPIP.so:7362-7397).
    @discardableResult
    public func unlockS1() throws -> UInt16 {
        let reply = try transact(0x9027, params: [0, 0, 0, 0, 0], readTimeout: 5)
        log("halfpress: 0x9027 UnlockS1Lock -> 0x\(String(format: "%04X", reply.code))")
        return reply.code
    }

    /// One line per probe step, for the session log and the HP-02 verdict table.
    public struct HalfPressProbeLine: Equatable {
        public let step: String
        public let text: String
    }

    /// Measures the two PTP half-press candidates without taking a picture:
    ///   A  0x9026 LockS1Lock(afArea 0) → D209 polled for `hold` → 0x9027
    ///   B  the same with afArea 1
    ///   C  D208 = 0x0200 (verified read-back) → 0x100E → D209 → D208 = 0x0004 → 0x100E
    /// C is skipped when the D208 arm cannot be verified: 0x100E after a
    /// dropped arm fires whatever was armed last, i.e. a real capture.
    /// Every lock is paired with its release even when a step throws.
    public func halfPressProbe(hold: TimeInterval = 1.2) -> [HalfPressProbeLine] {
        var lines: [HalfPressProbeLine] = []
        func add(_ step: String, _ text: String) {
            lines.append(HalfPressProbeLine(step: step, text: text))
            log("halfpress-probe \(step): \(text)")
        }
        func hex(_ c: UInt16) -> String { String(format: "0x%04X", c) }
        /// Distinct D209 values seen while polling every 50 ms for `seconds`.
        func watchD209(_ seconds: TimeInterval) -> String {
            var seq: [UInt16] = []
            let end = Date().addingTimeInterval(seconds)
            repeat {
                if let v = afStatus(), seq.last != v { seq.append(v) }
                Thread.sleep(forTimeInterval: 0.05)
            } while Date() < end
            return seq.isEmpty ? "D209 unreadable" : "D209 " + seq.map(hex).joined(separator: "→")
        }
        return batch {
            for (step, area) in [("A", UInt32(0)), ("B", UInt32(1))] {
                let t0 = Date()
                let lockCode: UInt16
                do { lockCode = try lockS1(afArea: area) } catch {
                    add(step, "0x9026(afArea=\(area)) failed — \(error.localizedDescription)")
                    continue
                }
                let seq = watchD209(hold)
                let release: String
                do { release = "0x9027 → " + hex(try unlockS1()) } catch { release = "0x9027 failed — \(error.localizedDescription)" }
                add(step, "0x9026(afArea=\(area)) → \(hex(lockCode)); \(seq); \(release); \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
            }
            // C — only with a verified arm: 0x100E after a dropped D208 write
            // executes whatever was armed last, i.e. takes a picture.
            do { try armD208Verified(0x0200, "S1_AF") } catch {
                add("C", "D208=0x0200 not verifiable on this body — skipped, 0x100E not sent (\(error.localizedDescription))")
                return lines
            }
            let t0 = Date()
            var text = "D208=0x0200 verified"
            do { let r = try transact(0x100E, params: [0, 0], readTimeout: 5); text += "; 0x100E → \(hex(r.code))" }
            catch { text += "; 0x100E failed — \(error.localizedDescription)" }
            text += "; " + watchD209(hold)
            do {
                try armD208Verified(0x0004, "CANCEL_S1")
                let r = try transact(0x100E, params: [0, 0], readTimeout: 5)
                text += "; cancel D208=0x0004 + 0x100E → \(hex(r.code))"
            } catch { text += "; cancel failed — \(error.localizedDescription)" }
            add("C", text + "; \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
            return lines
        }
    }

    /// Cancel a capture that has been initiated — 0x9030 CancelInitiateCapture
    /// (libfuji lib/fujiptp.h:379-395). Useful to unwedge a stuck shutter.
    @discardableResult
    public func cancelInitiateCapture() throws -> UInt16 {
        let reply = try transact(0x9030, params: [], readTimeout: 5)
        log("shutter: 0x9030 CancelInitiateCapture -> 0x\(String(format: "%04X", reply.code))")
        return reply.code
    }

    /// Transaction id of the last 0x9020 start — 0x9021 stop needs it back.
    private var movieStartTxid: UInt32 = 0
    public func startMovie() throws {
        // hkr/fuji-cam-wifi-tool commands.cpp:379-401: start = 0x9020 with
        // two zero params (8 bytes), and STOP must echo the START's
        // transaction id as its parameter. We were sending 0x9021 with no
        // param, which is why stop may not have registered.
        let tx = currentTxid
        let reply = try transact(0x9020, params: [0, 0], readTimeout: 5)
        try check(reply, "InitiateMovieCapture 0x9020")
        movieStartTxid = tx
        log("movie: 0x9020 recording started (txid=\(tx))")
    }
    public func stopMovie() throws {
        let reply = try transact(0x9021, params: [movieStartTxid], readTimeout: 5)
        try check(reply, "TerminateMovieCapture 0x9021")
        log("movie: 0x9021 recording stopped (start txid=\(movieStartTxid))")
    }

    public func openSession() throws {
        // fuji.c: at least 50 ms between init ack and OpenSession.
        usleep(60_000)
        try check(try transact(0x1002, params: [1]), "OpenSession")
    }

    public func getProp(_ code: UInt16, readTimeout: TimeInterval = 10) throws -> Data {
        let reply = try transact(0x1015, params: [UInt32(code)], readTimeout: readTimeout)
        try check(reply, String(format: "GetPropValue 0x%04X", code))
        return reply.data ?? Data()
    }

    /// Fetches GetDevicePropDesc (0x1014) and returns just the CurrentValue
    /// field as Int64, or nil if the descriptor is too short. Used as a
    /// fallback when GetDevicePropValue (0x1015) answers OK with an empty
    /// data phase — that happens on GFX100RF XApp for D01C/D023/D029 in
    /// idle liveview even though the descriptor still carries the real value.
    public func getPropDesc(_ code: UInt16, readTimeout: TimeInterval = 10) throws -> Int64? {
        let reply = try transact(0x1014, params: [UInt32(code)], readTimeout: readTimeout)
        try check(reply, String(format: "GetPropDesc 0x%04X", code))
        guard let data = reply.data, data.count >= 8 else { return nil }
        let v = FujiPTPClient.parsePropDesc(data, code: code, name: "?")
        return v.current
    }

    public func setProp(_ code: UInt16, payload: Data, readTimeout: TimeInterval = 10) throws {
        let reply = try transact(0x1016, params: [UInt32(code)], dataOut: payload,
                                 readTimeout: readTimeout)
        try check(reply, String(format: "SetPropValue 0x%04X", code))
    }

    public func setProp16(_ code: UInt16, _ value: UInt16, readTimeout: TimeInterval = 10) throws {
        var payload = Data()
        Self.append16(&payload, value)
        try setProp(code, payload: payload, readTimeout: readTimeout)
    }

    // MARK: - Event list / access gate

    /// Non-throwing pollEvents wrapper — swallows the return value but logs
    /// whether the poll succeeded. Used between setup steps where an event
    /// drain is defensive, not load-bearing, and where silent `try?` used
    /// to hide "camera stopped answering" diagnostics.
    public func drainEvents(_ context: String) {
        do {
            let events = try pollEvents()
            if events.isEmpty { return }
            if let count = events.last(where: { $0.code == 0xD222 })?.value {
                lastKnownObjectCount = count
            }
            // Highlight gallery-relevant codes so we can see when (or if) the
            // camera actually reports an object count / handle list update.
            let hits = events.filter { (c, _) in
                c == 0xD222 || c == 0xD401 || c == 0xD620 || c == 0xD621
                    || c == 0xD220 || c == 0xD52F || c == 0xD400
            }
            if !hits.isEmpty {
                let s = hits.map { String(format: "0x%04X=%d", $0.0, $0.1) }.joined(separator: " ")
                log("drain (\(context)): \(events.count) events, gallery-relevant: \(s)")
            } else {
                log("drain (\(context)): \(events.count) events")
            }
        } catch {
            log("drain (\(context)): FAILED — \(error.localizedDescription)")
        }
    }

    /// One 0xD212 poll: `u16 count` then count × {u16 code, u32 value}.
    /// A refused read means "no events", per libfuji — not an error.
    public func pollEvents(readTimeout: TimeInterval = 10) throws -> [(code: UInt16, value: UInt32)] {
        let reply = try transact(0x1015, params: [0xD212], readTimeout: readTimeout)
        guard reply.ok, let d = reply.data, d.count >= 2 else { return [] }
        // Length-tolerant parse: take min(declared count, what the bytes
        // hold), and surface any disagreement instead of dropping it —
        // across 3,244 logged polls the byte length matched 2+6n exactly,
        // so a mismatch would itself be news.
        let declared = Int(Self.u16(d, 0))
        let fits = (d.count - 2) / 6
        if declared != fits {
            log("events: D212 declared \(declared) entries but payload holds \(fits) (\(d.count) B) — parsing \(min(declared, fits))")
        }
        let trailing = d.count - 2 - min(declared, fits) * 6
        if trailing > 0 {
            let tail = d.suffix(trailing).map { String(format: "%02x", $0) }.joined()
            log("events: D212 has \(trailing) trailing bytes: \(tail)")
        }
        var events: [(UInt16, UInt32)] = []
        var at = 2
        for _ in 0..<min(declared, fits) {
            events.append((Self.u16(d, at), Self.u32(d, at + 2)))
            at += 6
        }
        return events
    }

    /// Polls until CameraState 0xDF00 (only ever delivered via the event list)
    /// leaves WAIT_FOR_ACCESS. Some firmware wants an OK pressed on the body.
    public func waitForAccess(timeout: TimeInterval = 180) throws -> UInt32 {
        let deadline = Date().addingTimeInterval(timeout)
        var hinted = false
        var state: UInt32?
        while Date() < deadline {
            for (code, value) in try pollEvents() {
                log(String(format: "event 0x%04X = %d", code, value))
                if code == 0xDF00 { state = value }
            }
            if let s = state, s != 0 { return s }
            if !hinted, state == 0 {
                log("camera is asking for access — press OK on the body if it shows a prompt")
                hinted = true
            }
            usleep(100_000)
        }
        throw FujiPTPError.timeout("camera never granted access (DF00 stayed \(state.map(String.init) ?? "unseen"))")
    }

    // MARK: - XApp setup sequence

    /// The full `wifi-from-bt` negotiation after OpenSession, in libfuji's
    /// exact order. Gallery steps tolerate per-step refusals (recorded in
    /// `skipped`) so a first live run reports how far the camera lets us go.
    public func xappSetup(clientState: UInt16 = 5,
                          interface: String = "en0",
                          host: String = "192.168.0.1") throws -> SetupSummary {
        var summary = SetupSummary()

        summary.cameraState = try waitForAccess()
        log("access granted, camera state \(summary.cameraState)")

        // Full libfuji fuji_config_liveview 8-step legacy sequence
        // (fuji.c:602-716). Prior attempts to write DF01 / DF00 in isolation
        // all hang because the camera needs the whole ritual completed before
        // any single write is committed. Steps that fail are logged; the flow
        // continues so we can see how far the camera lets us get.

        // Step 1: DF01 = 5 (REMOTE_MODE — legacy pre-XApp value).
        do {
            try setProp16(0xDF01, 5, readTimeout: 300)
            log("legacy step 1: DF01 = 5 ok")
        } catch {
            log("legacy step 1: DF01 = 5 refused (\(error.localizedDescription))")
        }

        // Step 2: DF24 = 0x2000C echo (RemoteVersion). libfuji's XApp path
        // says early-return here, but on GFX100RF empirically skipping
        // this makes 0x902B GetDeviceInfo hang 30 s and the session dies.
        // Keeping the write is what actually works on this body.
        do {
            var payload = Data()
            Self.append32(&payload, 0x2000C)
            try setProp(0xDF24, payload: payload, readTimeout: 60)
            log("legacy step 2: DF24 RemoteVersion = 0x2000C ok")
        } catch {
            log("legacy step 2: DF24 echo refused (\(error.localizedDescription))")
        }

        // Step 3: 0x902B GetDeviceInfo (Fuji vendor). fuji.c:692. Format is
        // Fuji-specific, not standard PTP DeviceInfo — treat as opaque.
        do {
            let reply = try transact(0x902B, readTimeout: 30)
            log("legacy step 3: GetDeviceInfo 0x902B → 0x\(String(format: "%04X", reply.code)) (\(reply.data?.count ?? 0) B)")
            // Full hex into the session log: libgphoto2 parses this blob as
            // embedded property descriptors — it may carry current values +
            // enums for props whose GetPropDesc comes back empty over XApp.
            // Keeping the raw bytes in every log makes the format crackable
            // offline.
            if let d = reply.data, !d.isEmpty {
                lastDeviceInfoBlob = d
                log("legacy step 3: 0x902B raw = \(d.map { String(format: "%02x", $0) }.joined())")
            }
        } catch {
            log("legacy step 3: GetDeviceInfo refused (\(error.localizedDescription))")
        }
        // Step 3a SKIPPED — libfuji + libgphoto2 fujiptpip.c never issue
        // 0x1001 on Fuji mid-session (X-T4 returns empty, gphoto uses a
        // hardcoded fallback). Was diagnostic-only, adds no value at
        // runtime and one more RTT slowing bootstrap.
        log("legacy step 3a: SKIP (standard 0x1001 unused by libfuji/libgphoto2 on Fuji)")

        // Step 3b: read DF25 RemoteGetObjectVersion. libfuji uses this as the
        // `remote_image_view_version` gate for entering the gallery path;
        // if it's -1 (unreadable) the client is expected to skip gallery.
        do {
            let d = try getProp(0xDF25, readTimeout: 3)
            let ver = d.count >= 4 ? Self.u32(d, 0) : 0
            log(String(format: "legacy step 3b: DF25 RemoteGetObjectVersion = 0x%08X (%d B)", ver, d.count))
        } catch {
            log("legacy step 3b: DF25 read failed — \(error.localizedDescription)")
        }

        // Steps 4-7 RESTORED — first attempt to skip them per libfuji XApp
        // guard broke gallery bootstrap on GFX100RF (0x9054 → 0x2009 then
        // stream desynced). Keep the working sequence.
        let bootTxid = txid
        var openCaptureOK = false
        do {
            let reply = try transact(0x101C, params: [0, 0], readTimeout: 30)
            log("legacy step 4: InitiateOpenCapture 0x101C → 0x\(String(format: "%04X", reply.code)) (txid=\(bootTxid))")
            openCaptureOK = reply.ok
            if openCaptureOK { lastCaptureTxid = bootTxid; openCaptureTxid = bootTxid }
        } catch {
            log("legacy step 4: InitiateOpenCapture refused (\(error.localizedDescription))")
        }

        drainEvents("step")
        usleep(50_000)

        log("legacy step 5: socket connects deferred (opened on-demand for liveview)")

        drainEvents("step")

        // Step 6: TerminateOpenCapture with the bootstrap txid. RESTORED.
        //
        // b3a8dab removed this so the liveview entry could reuse the bootstrap
        // capture, on the strength of one 2026-09-03 session in which a second
        // 0x101C hung. That session had an EMPTY card (D222=0) — a different
        // condition. Every session with pictures on the card that entered
        // liveview repeatedly (2026-08-22, 2026-08-24, session.log:72752-72957)
        // ran this exact order: bootstrap 0x101C → 0x1018 → DF00=6 → DF01=20,
        // then a fresh 0x101C at liveview entry. Keeping the capture open
        // instead (2026-09-07, 56 objects) made 0x9054 hang forever, then the
        // liveview DF00 write hung and DF01=22 came back 0x2002.
        //
        // The open capture is closed here whatever 0x1018 answers, so the
        // liveview entry always issues its own 0x101C. Nothing in gallery mode
        // may run with a capture open.
        if openCaptureOK {
            do {
                let reply = try transact(0x1018, params: [bootTxid], readTimeout: 15)
                log("legacy step 6: TerminateOpenCapture 0x1018(txid=\(bootTxid)) → 0x\(String(format: "%04X", reply.code))")
            } catch {
                log("legacy step 6: TerminateOpenCapture refused (\(error.localizedDescription)) — continuing, capture treated as closed")
            }
        }
        openCaptureTxid = 0
        lastCaptureTxid = 0

        do {
            try setProp16(0xDF00, 6)
            log("legacy step 7: DF00 CameraState = 6 ok")
        } catch {
            log("legacy step 7: DF00 write refused (\(error.localizedDescription))")
        }

        drainEvents("step")
        drainEvents("step")

        // Step 8: DF01 = 20 for XApp (or 11 for pre-XApp remote_img_view).
        // fuji.c:760 uses 11; XApp path uses 20 per fuji.c:709.
        let bootstrapState: UInt16 = 20
        log("legacy step 8: DF01 = \(bootstrapState) (XApp bootstrap; caller wanted \(clientState))")
        try setProp16(0xDF01, bootstrapState, readTimeout: 300)
        // Fuji Wireless Tether protocol (fudge jank.c): every SetPropValue
        // must be followed by a matching GetPropValue to commit. This one is
        // load-bearing for the DF01=20 bootstrap.
        do { _ = try getProp(0xDF01); log("legacy step 8: DF01 read-back ok") }
        catch { log("legacy step 8: DF01 read-back failed — \(error.localizedDescription)") }
        drainEvents("step")

        if openCaptureOK {
            remoteModeReady = true
        }

        // Gallery configuration, libfuji order.
        // A refused op is expected and just recorded in `skipped`. A timeout
        // means the socket stream is desynced — every subsequent recv will
        // block for its own timeout, and the app appears to hang for tens
        // of seconds until macOS force-quits it. Bail out on first timeout
        // and let the caller decide whether to give up on the session.
        // Each step is independent — a timeout on one doesn't kill the rest.
        // Recv timeout alone leaves the socket in a clean state (transact's
        // partial-body check will hard-fail via streamDesynced only if bytes
        // were mid-container). After every step we poll D212 (EventsList) —
        // libfuji `fuji_config_image_gallery` does the same, and the
        // "camera stops responding if this isn't done during setup" comment
        // in fuji.c:458 says missing this poll drops the session mid-setup.
        func step(_ name: String, _ body: () throws -> Void) {
            if streamDesynced {
                summary.skipped.append(name + " (skipped — stream desynced)")
                log("\(name) skipped — stream desynced")
                return
            }
            do { try body(); log("\(name) ok") }
            catch {
                summary.skipped.append(name)
                log("\(name) refused (\(error.localizedDescription))")
            }
            drainEvents("step")
        }

        // XApp bootstrap. libfuji `fuji_xapp_config_gallery` (fuji.c:277-326)
        // steps 1-4:
        //   1. GET DF28 (RemotePhotoViewExVersion) — save value
        //   2. SET DF28 = that value (mirror-back). NOT hardcoded 3.
        //   3. SET D226 (CompressSmall) = u16 0
        //   4. SET D227 (EnableCorrectFileSize) = u16 0
        step("DF28 read+mirror-back") {
            let v = try self.getProp(0xDF28)
            try self.setProp(0xDF28, payload: v)
        }
        step("D226 CompressSmall = 0") { try self.setProp16(0xD226, 0) }
        step("D227 EnableCorrectFileSize = 0") { try self.setProp16(0xD227, 0) }

        // Gallery ops (0x9050/9053/9054/9055 + D620/D621) intentionally
        // skipped from the initial bootstrap. Empirically the camera drops
        // the TCP session after this burst on GFX100RF (visible as D620
        // timeout followed by everything downstream failing with "No open
        // camera session"). Recipe/Liveview modes don't need them; Gallery
        // mode calls `refreshGallery()` explicitly which pays the cost only
        // when the user actually wants the object list.
        step("D244 storage id") { _ = try self.getProp(0xD244, readTimeout: 3) }

        return summary
    }

    /// Standard PTP file browse — the path libgphoto2 uses for Fuji cameras
    /// on PTPIP (library.c:9829-9856, ptp.c:3437). D620/D621 are XApp-only
    /// properties whose unlock (9050/9053/9054/9055 probe burst) empirically
    /// drops the GFX100RF session, so we deliberately avoid them.
    ///
    /// Flow:
    ///   1. GetStorageIDs (0x1004)
    ///   2. For each storage: GetObjectHandles (0x1007) with root filter
    ///   3. Return handles for the UI to iterate via `getObjectInfo` and
    ///      `getThumb` (standard PTP 0x1008 and 0x100A).
    /// libfuji `fuji_xapp_config_gallery` (fuji.c:277-326) probe + read
    /// sequence. Standard PTP (0x1004/0x1007) is refused by GFX100RF XApp
    /// firmware; the XApp gallery path goes through Fuji extension opcodes
    /// with a sentinel handle. Requires at least one photo on the SD card
    /// — vcam models an empty-card response as 0x2009 InvalidObjectHandle
    /// and the real camera may drop the TCP session in that state.
    ///
    /// Bail on the very first failure (do NOT retry) — repeated probes on
    /// an empty/upset camera are the empirical trigger for session drop.
    /// Result of the XApp gallery probe. `sentinelThumb` is the JPEG the
    /// camera returned to the 0x9055 sentinel probe — that's the newest
    /// object's thumbnail, cheaply captured. Per-handle 0x9055 with a real
    /// handle is refused by GFX100RF (0x2009 InvalidObjectHandle), so this
    /// is the only way to actually see a thumb for the first item.
    public struct GallerySnapshot {
        public var objectCount: UInt32?
        public var handles: [UInt32]
        public var sentinelThumb: Data?
    }

    public func refreshGallery() throws -> GallerySnapshot {
        return try batch {
            // Empty card: the camera has announced D222=0, so there is no
            // newest object for 0x9054/0x9055 to resolve. Send nothing —
            // on 2026-09-03 the probe answered 0x2009 and the session then
            // died. An unknown count (nil) still probes as before.
            if lastKnownObjectCount == 0 {
                log("gallery: card is empty (D222=0) — skipping the probe burst")
                return GallerySnapshot(objectCount: 0, handles: [], sentinelThumb: nil)
            }
            // No preamble — xappSetup already set DF00=6 and DF01=20 during
            // bootstrap, and a duplicate write here empirically causes the
            // camera to return 0x2002 SessionNotOpen for the next probe.
            // Sentinel handle for the probe ops. libfuji uses 0x10000001 for
            // the first-object slot regardless of what's actually there.
            let sentinel: UInt32 = 0x10000001

            // 0x9054/0x9055 with the sentinel are a PROBE for the newest
            // object, and 0x9050/0xD22B/0x9053 prime the import view. None of
            // them enumerate anything: the enumeration is the object count in
            // 0xD620 and then handles 1..N. A camera whose newest-object slot
            // is not resolvable answers 0x2009 InvalidObjectHandle here, which
            // says nothing about how many objects the card holds — so a
            // failure at any of these steps must NOT abandon the refresh.
            // Bailing is what made the gallery come back empty on a card that
            // has pictures on it. (Retrying the SAME opcode still kills the
            // session; continuing to the NEXT one does not.)
            var sentinelThumb: Data?

            if !sendGallerySentinelInfo {
                log("gallery: 0x9054 sentinel probe skipped (payload unused; late DATA-only answers left an owed id all session)")
            } else if let r = try? transact(0x9054, params: [sentinel], readTimeout: 5) {
                log("gallery: 0x9054 GetExtensionObjectInfo → 0x\(String(format: "%04X", r.code)) (\(r.data?.count ?? 0) B)")
                if !r.ok { log("gallery: 0x9054 has no newest-object slot — continuing to the real enumeration") }
            } else {
                log("gallery: 0x9054 no answer — continuing")
            }

            if let r = try? transact(0x9055, params: [sentinel], readTimeout: 15) {
                log("gallery: 0x9055 GetExtensionThumb → 0x\(String(format: "%04X", r.code)) (\(r.data?.count ?? 0) B)")
                if r.ok, let d = r.data, d.count > 100 { sentinelThumb = d }
            } else {
                log("gallery: 0x9055 no answer — continuing")
            }

            if let r = try? transact(0x9050, readTimeout: 5) {
                log("gallery: 0x9050 GetImageImportFolders → 0x\(String(format: "%04X", r.code))")
            } else {
                log("gallery: 0x9050 no answer — continuing")
            }

            if let d = try? getProp(0xD22B, readTimeout: 5) {
                log("gallery: D22B read ok (\(d.count) B)")
            } else {
                log("gallery: D22B no answer — continuing")
            }

            if let r = try? transact(0x9053, params: [0, 30000], readTimeout: 15) {
                log("gallery: 0x9053 GetImageImportDates → 0x\(String(format: "%04X", r.code))")
            } else {
                log("gallery: 0x9053 no answer — continuing")
            }

            var objectCount: UInt32?
            do {
                let d = try getProp(0xD620, readTimeout: 10)
                if d.count >= 4 {
                    objectCount = Self.u32(d, 0)
                    log("gallery: D620 → \(objectCount!) objects")
                }
            } catch {
                log("gallery: D620 failed — \(error.localizedDescription)")
            }

            // D621 stays in the ritual (libfuji reads and discards it),
            // but its values are NOT object handles — feeding them to any
            // object opcode gets 0x2009. The real handle namespace is
            // sequential 1..N (libfuji synthesizes exactly that and it is
            // what fudge ships against real XApp firmware).
            do {
                let d = try getProp(0xD621, readTimeout: 30)
                if d.count >= 4 {
                    let n = Int(Self.u32(d, 0))
                    log("gallery: D621 ritual read → \(n) entries (payload \(d.count) B) — informational only, not the handle namespace")
                }
            } catch {
                log("gallery: D621 failed — \(error.localizedDescription)")
            }
            var handles: [UInt32] = []
            if let n = objectCount, n > 0 {
                // Newest-first so the grid leads with recent shots.
                handles = (1...n).reversed().map { $0 }
                log("gallery: handle namespace = sequential 1..\(n) (newest-first in UI)")
            }

            return GallerySnapshot(objectCount: objectCount, handles: handles, sentinelThumb: sentinelThumb)
        }
    }

    /// Parses a PTP DeviceInfo blob and logs the operations / events /
    /// device-property codes the camera reports as supported. Layout per
    /// PIMA 15740: u16 stdVer, u32 vendorExtID, u16 vendorExtVer,
    /// PTP-string vendorExtDesc, u16 functionalMode, then three arrays of
    /// u16 preceded by a u32 count each: OperationsSupported,
    /// EventsSupported, DevicePropertiesSupported.
    private static func logDeviceInfo(_ d: Data, log: (String) -> Void) {
        guard d.count >= 10 else {
            log("deviceInfo: too short (\(d.count) B)")
            return
        }
        var at = d.startIndex
        let stdVer = u16(d, at - d.startIndex); at += 2
        let vendorExtID = u32(d, at - d.startIndex); at += 4
        let vendorExtVer = u16(d, at - d.startIndex); at += 2
        // PTP string: u8 len (in u16 units, includes terminator), then UTF-16LE.
        let strLen = Int(d[at])
        at += 1
        at += strLen * 2  // skip the string bytes
        guard at + 2 <= d.endIndex else { log("deviceInfo: truncated at vendorExtDesc"); return }
        _ = u16(d, at - d.startIndex); at += 2  // functionalMode
        // Skip another PTP string: model name.
        guard at < d.endIndex else { return }
        let modelLen = Int(d[at]); at += 1; at += modelLen * 2
        guard at < d.endIndex else { return }
        let devVerLen = Int(d[at]); at += 1; at += devVerLen * 2
        guard at < d.endIndex else { return }
        let snLen = Int(d[at]); at += 1; at += snLen * 2

        log(String(format: "deviceInfo: stdVer=0x%04X vendorExtID=0x%08X vendorExtVer=0x%04X",
                   stdVer, vendorExtID, vendorExtVer))

        func readU16Array(_ label: String) -> [UInt16] {
            guard at + 4 <= d.endIndex else { return [] }
            let n = Int(u32(d, at - d.startIndex))
            at += 4
            var out: [UInt16] = []
            for _ in 0..<n {
                guard at + 2 <= d.endIndex else { break }
                out.append(u16(d, at - d.startIndex))
                at += 2
            }
            log("deviceInfo: \(label) (\(out.count)) = \(out.map { String(format: "0x%04X", $0) }.joined(separator: " "))")
            return out
        }
        _ = readU16Array("OperationsSupported")
        _ = readU16Array("EventsSupported")
        _ = readU16Array("DevicePropertiesSupported")
    }

    /// Standard PTP GetObjectInfo (0x1008) for one handle.
    public func getObjectInfo(_ handle: UInt32) throws -> Data {
        let reply = try transact(0x1008, params: [handle], readTimeout: 10)
        try check(reply, "GetObjectInfo")
        return reply.data ?? Data()
    }

    /// Fuji extension GetExtensionThumb (0x9055) for one handle. XApp uses
    /// this instead of standard PTP GetThumb (0x100A), which times out on
    /// GFX100RF in XApp mode.
    public func getExtensionThumb(_ handle: UInt32) throws -> Data {
        let reply = try transact(0x9055, params: [handle], readTimeout: 30)
        try check(reply, "GetExtensionThumb")
        return reply.data ?? Data()
    }

    /// Downloads a full-size object via libfuji's XApp file-download ritual
    /// (`fuji_download_file_ex`, lib/fuji.c:747-834):
    ///   1. SetPropValue16 0xD226 = 2  (prologue)
    ///   2. GetObjectInfo (0x1008, standard PTP)
    ///   3. GetPartialObject (0x101B) loop until full size fetched
    ///   4. SetPropValue16 0xD226 = 2  (epilogue — libfuji sets 2 not 0)
    ///
    /// `shouldContinue` is polled before every chunk; when it returns false
    /// (or close() has begun) the pull stops between two complete
    /// transactions, runs the epilogue, and throws `FujiPTPError.cancelled`
    /// with the stream still in sync. `transferActive` is true for the
    /// whole call so enterRemoteMode can refuse instead of queueing.
    public func downloadObject(_ handle: UInt32,
                                progress: ((Int, Int) -> Void)? = nil,
                                shouldContinue: (() -> Bool)? = nil) throws -> Data {
        return try batch {
            if let stop = transferStopReason(shouldContinue) { throw stop }
            setTransferActive(true)
            defer { setTransferActive(false) }
            // Exact order from libfuji fuji_download_file_ex (fuji.c:790-860):
            // D227 EnableCorrectFileSize = 1 BEFORE GetObjectInfo, then
            // D226 CompressSmall = 2, then GetObjectInfo — only with D227=1
            // does oi.compressed_size report the TRUE size; with D227=0 it
            // lies as ~100 KB and the download stops truncated. Our old
            // code set D226=2 but never D227=1, so full-res pulls came back
            // small. Restore D227=0 in the epilogue.
            do { try setProp16(0xD227, 1, readTimeout: 3) }
            catch { log("download: D227=1 prologue failed — \(error.localizedDescription)") }
            do { try setProp16(0xD226, 2, readTimeout: 3) }
            catch { log("download: D226=2 prologue failed — \(error.localizedDescription)") }

            // GetObjectInfo — mandatory for remote_version > 0x20006, and
            // now carries the correct compressed_size (offset 8, u32).
            var total: UInt32 = 0
            if let info = try? transact(0x1008, params: [handle], readTimeout: 5),
               let d = info.data, d.count >= 12 {
                let declared = Self.u32(d, 8)
                // 0xFFFFFFFF = the size saturated (files > 4 GB, e.g. long
                // movies). Don't trust it as a total — fall back to
                // short-read EOF, or the loop never terminates.
                total = declared == 0xFFFF_FFFF ? 0 : declared
                log("download: GetObjectInfo compressed_size = \(declared)\(declared == 0xFFFF_FFFF ? " (saturated >4GB — using short-read EOF)" : " B")")
            }

            let chunkSize: UInt32 = 1024 * 1024
            var out = Data()
            var offset: UInt32 = 0
            var cancelled = false
            while true {
                if let stop = transferStopReason(shouldContinue) {
                    if case .notConnected = stop { throw stop }
                    log("download: cancelled after \(out.count) B (expected \(total)) — stream in sync")
                    cancelled = true
                    break
                }
                let reply = try transact(0x101B,
                                         params: [handle, offset, chunkSize],
                                         readTimeout: 30)
                try check(reply, "GetPartialObject")
                guard let d = reply.data, !d.isEmpty else { break }
                out.append(d)
                offset += UInt32(d.count)
                progress?(Int(offset), total > 0 ? Int(total) : -1)
                // Keepalive: the camera HANGS on all object commands if a
                // download stalls; libfuji pumps events between partial
                // reads to keep it live (jank.c:92-171). Cheap D212 poll.
                _ = try? getProp(0xD212, readTimeout: 2)
                if total > 0 { if offset >= total { break } }
                else if d.count < Int(chunkSize) { break }
            }

            // Epilogue: restore. Runs on cancel too — the stream is in sync
            // and D227=1 must not leak into the next GetObjectInfo.
            try? setProp16(0xD227, 0, readTimeout: 3)
            try? setProp16(0xD226, 2, readTimeout: 3)
            if cancelled { throw FujiPTPError.cancelled }

            log("download: pulled \(out.count) B (expected \(total))")
            return out
        }
    }

    /// Full REMOTE_MODE bring-up, mirroring fudge-legacy-android's
    /// `fuji_setup_remote_mode`. This is what the camera actually waits on
    /// to drop the "waiting for connection" screen: ClientState=5 alone
    /// leaves the camera in a half-connected state where property writes are
    /// silently dropped and 55742 stays closed.
    ///
    /// Sequence:
    ///   1. Echo `RemoteVersion` (0xDF24) = 0x2000C — tells the camera the
    ///      client understands REMOTE_MODE.
    ///   2. `GetDeviceInfo` opcode 0x902B — Fuji's own device info dump.
    ///   3. `InitiateOpenCapture` opcode 0x101C params (0, 0) — the trigger
    ///      that makes the camera open 55741 and 55742 on its side.
    ///   4. Drain events.
    ///   5. TCP-connect our own sides of 55741 (event) and 55742 (video).
    ///   6. Drain events again.
    ///   7. `TerminateOpenCapture` opcode 0x1018 with the txid from step 3.
    ///      Sockets stay open; only the "open capture" transaction ends.
    /// Returns the 0x902B capability blob read after InitiateOpenCapture
    /// (the pre-entry blob carries placeholder currents), or nil when the
    /// camera did not answer it.
    @discardableResult
    public func enterRemoteMode(interface: String = "en0",
                                host: String = "192.168.0.1") throws -> Data? {
        // Checked before taking ioLock: a mode switch queued behind a
        // multi-second pull is exactly the hang the app used to show.
        if transferActive {
            log("liveview: entry refused — an object transfer holds the command channel")
            throw FujiPTPError.busy("object transfer in progress")
        }
        return try batch { try enterRemoteModeLocked(interface: interface, host: host) }
    }

    private func enterRemoteModeLocked(interface: String,
                                        host: String) throws -> Data? {
        // The 2026-08-24 liveview entry, verbatim from session.log:72835-72957
        // — the order that entered liveview repeatedly on this GFX100RF with
        // pictures on the card. libfuji fuji_config_image_gallery /
        // fuji_config_liveview agree on the shape: CameraState first, events,
        // ClientState, DF2A, then InitiateOpenCapture and the aux sockets.
        //
        // 1. CameraState = 6 (REMOTE_ACCESS), then drain twice — the camera
        //    confirms the state and pushes a property refresh. Writing DF01
        //    first left DF00 stale and the session half-open.
        try setProp16(0xDF00, 6, readTimeout: 5)
        log("liveview: DF00 CameraState = 6 ok")
        drainEvents("post-DF00")
        drainEvents("post-DF00")

        // 2. ClientState = 22 (FUJI_MODE_REMOTE_LIVE_VIEW_XAPP). Long timeout:
        //    the body may show an accept dialog on first connect.
        try setProp16(0xDF01, 22, readTimeout: 60)
        log("liveview: DF01 ClientState = 22 ok")
        drainEvents("post-DF01")

        // 3. DF2A (RemoteExVersion): read it and write the SAME value back,
        //    unconditionally. The write is not bookkeeping — the camera takes
        //    700-880 ms on it and it is what arms the liveview capture:
        //    every successful entry on 2026-08-20..24 has SetProp(0xDF2A)
        //    right before its 0x101C (session.log:72954 tx=106 706 ms →
        //    tx=107 0x101C 47 ms), and every entry since 2026-09-03, when
        //    the write was skipped because the value already read
        //    02000000, timed out on the 0x101C. Restored on 2026-09-10 and
        //    confirmed on the GFX100RF (SetProp 721 ms → 0x101C 54 ms →
        //    sockets → 58 fps → shutter FILE WRITTEN). libfuji does GET then
        //    SET too. The value being equal is irrelevant; the write is the
        //    handshake.
        let df2a = try getProp(0xDF2A)
        try setProp(0xDF2A, payload: df2a)
        log("liveview: DF2A echoed \(df2a.map { String(format: "%02x", $0) }.joined()) (\(df2a.count) B)")

        // 4. A FRESH InitiateOpenCapture. The bootstrap closed its own with
        //    0x1018, so there is never a second live capture here. Record the
        //    txid: leaving liveview terminates exactly this one.
        let captureTxid = txid
        let reply = try transact(0x101C, params: [0, 0], readTimeout: 10)
        try check(reply, "InitiateOpenCapture")
        lastCaptureTxid = captureTxid
        openCaptureTxid = captureTxid
        log("liveview: InitiateOpenCapture 0x101C → 0x\(String(format: "%04X", reply.code)) (txid=\(captureTxid))")
        drainEvents("mode-switch")
        drainEvents("mode-switch")

        // 5. Refetch the capability blob AFTER 0x101C: the pre-entry blob
        //    carries placeholder currents (ISO 0xFFFFFFFF, drive mode [0,0]).
        var blob: Data?
        if let r = try? transact(0x902B, readTimeout: 5), let d = r.data, !d.isEmpty {
            blob = d
            lastDeviceInfoBlob = d
        }

        // 6. 50 ms (libfuji's observed minimum before 55741/55742 accept),
        //    then the aux sockets — event first, video second, drainer and
        //    2 MB rcvbuf inside openLiveviewSockets. Sockets go LAST so the
        //    reader the caller spawns starts draining within milliseconds.
        //    No TerminateOpenCapture here: that belongs to leaving liveview.
        usleep(50_000)
        try openLiveviewSockets(interface: interface, host: host)

        remoteModeReady = true
        return blob
    }

    // MARK: - Proof of transfer

    /// Fetches one thumbnail by SEQUENTIAL 1-based index.
    ///
    /// SETTLED (vcam + libfuji + ImportCore, all three agreeing):
    /// - 0x9054/0x9055 are SENTINEL-ONLY opcodes — vcam's firmware model
    ///   literally returns Invalid_ObjectHandle for any param other than
    ///   0x10000001, which selects the newest object. That is why the
    ///   refresh ritual's 0x9055 succeeded and every per-handle call got
    ///   0x2009: the opcode was never a per-image thumbnail call.
    /// - The per-image path is the STANDARD pair 0x1008 GetObjectInfo →
    ///   0x100A GetThumb. GetObjectInfo is MANDATORY first: on bodies
    ///   with remote_version > 0x20006 (this one reports 0x2000C),
    ///   GetThumb blocks forever without it (libfuji fuji.c:622).
    /// - The handle namespace is 1-based sequential indices 1..N, where
    ///   N is the object count (0xD222 event / 0xD620). The 0xD621
    ///   "handles" (0x189, 0x187, …) are NOT valid for object traffic.
    public func getThumb(_ seq: UInt32) throws -> Data {
        let info = try transact(0x1008, params: [seq], readTimeout: 10)
        try check(info, "GetObjectInfo(\(seq))")
        log("thumb[\(seq)]: 0x1008 GetObjectInfo → \(info.data?.count ?? 0) B")
        let reply = try transact(0x100A, params: [seq], readTimeout: 30)
        try check(reply, "GetThumb(\(seq))")
        guard let d = reply.data, !d.isEmpty else {
            throw FujiPTPError.timeout("empty thumbnail")
        }
        log("thumb[\(seq)]: 0x100A GetThumb → \(d.count) B")
        return d
    }

    public func getObject(_ handle: UInt32, readTimeout: TimeInterval = 120) throws -> Data {
        let reply = try transact(0x1009, params: [handle], readTimeout: readTimeout)
        try check(reply, "GetObject")
        guard let d = reply.data, !d.isEmpty else {
            throw FujiPTPError.timeout("empty object")
        }
        return d
    }
}
