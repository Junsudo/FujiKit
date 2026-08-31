import Foundation
import ImageCaptureCore

/// Remote capture over PTP, for pulling a fresh frame whose metadata reveals
/// what a just-changed property controls.
///
/// In tether-shooting mode the body writes the frame to SDRAM rather than the
/// card, so the flow mirrors the libusb path proven earlier: InitiateCapture,
/// poll GetObjectHandles until a handle appears, then GetObject to pull the
/// bytes. Everything rides ImageCaptureCore's raw PTP pipe.
public extension FujiPTPClient {

    /// Triggers one exposure, waiting out a busy camera.
    func initiateCapture() async throws {
        for attempt in 0..<20 {
            let (_, response) = try await sendRaw(0x100E, params: [0, 0])  // InitiateCapture
            do { try Self.check(response); return }
            catch FujiPTPError.ptpFailed(0xA002) {  // busy: still flushing the last frame
                try await Task.sleep(nanoseconds: 1_500_000_000)
                if attempt == 19 { throw FujiPTPError.ptpFailed(0xA002) }
            }
        }
    }

    /// Object handles currently on the camera (SDRAM in tether mode).
    func objectHandles() async throws -> [UInt32] {
        // GetObjectHandles: storage 0xFFFFFFFF (all), format 0, association 0.
        let (data, response) = try await sendRaw(0x1007, params: [0xFFFFFFFF, 0, 0])
        try Self.check(response)
        return Self.parseHandleArray(data)
    }

    /// Pulls a whole object by handle.
    func getObject(_ handle: UInt32) async throws -> Data {
        let (data, response) = try await sendRaw(0x1009, params: [handle], timeout: 60)
        try Self.check(response)
        return data
    }

    /// Frees a just-captured frame from the camera's buffer.
    ///
    /// 0x100B is DeleteObject; 0x101B is GetPartialObject and releases nothing.
    /// `protecting` is the set of handles that existed before the capture — the
    /// card's own images — and this refuses to touch any of them. Without that
    /// guard a stray handle here erases the user's photos.
    func deleteObject(_ handle: UInt32, protecting: Set<UInt32> = []) async throws {
        guard !protecting.contains(handle) else { return }
        let (_, response) = try await sendRaw(0x100B, params: [handle])  // one param
        try Self.check(response)
    }

    /// Drains Fujifilm's event queue by reading the EventsList property (0xD212).
    ///
    /// This is the step the working C implementation polled after every capture.
    /// Fujifilm queues state changes there, and if the host never consumes them
    /// the body starts refusing later commands with vendor code 0xA002.
    @discardableResult
    func drainEvents() async -> Int {
        guard let (data, response) = try? await sendRaw(0x1015, params: [0xD212]),
              (try? Self.check(response)) != nil, data.count >= 2 else { return 0 }
        let count = data.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }.littleEndian
        return Int(count)
    }

    /// Captures a frame and returns its bytes, waiting for the handle to appear.
    func captureAndFetch(pollSeconds: Double = 8) async throws -> Data {
        // Never bulk-delete here: objectHandles() asks for every object in every
        // store, so deleting them all would wipe the card. Only frames that
        // appear *after* this point are ours to release.
        await drainEvents()          // start from a clean queue
        let before = (try? await objectHandles()) ?? []
        try await initiateCapture()
        let deadline = Date().addingTimeInterval(pollSeconds)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 400_000_000)
            // Consuming events is what the working C flow polled between
            // captures; skipping it is what wedges the camera.
            await drainEvents()
            let now = (try? await objectHandles()) ?? []
            // Prefer a handle that wasn't there before; else take the newest.
            // Only a handle that appeared after the trigger is ours.
            if let fresh = now.first(where: { !before.contains($0) }) {
                let data = try await getObject(fresh)
                try? await deleteObject(fresh, protecting: Set(before))
                await drainEvents()
                return data
            }
        }
        // No new handle appeared. Do not fall back to "whatever is newest" —
        // that is a card image, and reading or deleting it is not what was asked.
        throw FujiPTPError.timeout("no captured frame appeared")
    }

    // Raw PTP passthrough shared with the capture ops.
    private func sendRaw(_ code: UInt16, params: [UInt32],
                         outData: Data? = nil, timeout: TimeInterval = 15) async throws -> (Data, Data) {
        guard let device = openedDevice else { throw FujiPTPError.notConnected }
        let command = Self.commandContainer(code: code, params: params)
        return try await withCheckedThrowingContinuation { cont in
            device.requestSendPTPCommand(command, outData: outData) { d, r, e in
                if let e { cont.resume(throwing: e) }
                else { cont.resume(returning: (d ?? Data(), r ?? Data())) }
            }
        }
    }

    static func parseHandleArray(_ data: Data) -> [UInt32] {
        guard data.count >= 4 else { return [] }
        let count = Int(data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian)
        var handles: [UInt32] = []
        var o = 4
        for _ in 0..<count where o + 4 <= data.count {
            let h = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt32.self) }.littleEndian
            handles.append(h)
            o += 4
        }
        return handles
    }
}
