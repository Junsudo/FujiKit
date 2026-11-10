import AppKit
import CoreImage.CIFilterBuiltins
import FujiPTP
import FujiXSDK
import SwiftUI

// MARK: - Render

/// Draws each state of the window to a PNG, without a camera and without
/// showing anything, so the design can be judged. `FUJI_TETHER_RENDER=<dir>`.
/// `FUJI_TETHER_CHROME=<png>` instead opens the real window for a moment and
/// clicks the top bar through AppKit, to prove the title bar does not eat it.
@MainActor
enum TetherRender {
    /// Set while drawing PNGs, where layers do not reach the bitmap.
    nonisolated(unsafe) static var active = false

    static func run(into folder: String) {
        active = true
        NSApplication.shared.setActivationPolicy(.prohibited)
        let dir = URL(fileURLWithPath: folder)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let photo = ProcessInfo.processInfo.environment["FUJI_TETHER_RENDER_PHOTO"].flatMap { NSImage(contentsOfFile: $0) }
        let height = ProcessInfo.processInfo.environment["FUJI_TETHER_RENDER_HEIGHT"].flatMap(Double.init) ?? 860
        let size = CGSize(width: 1360, height: height)
        if let shot = ProcessInfo.processInfo.environment["FUJI_TETHER_CHROME"] {
            active = false    // a real window: the liveview goes through its layer
            chrome(shot: shot, photo: photo, size: size)
            return
        }
        for scene in TetherDemoScene.allCases {
            let host = NSHostingView(rootView: TetherRoot(tether: .demo(scene, photo: photo)))
            let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -9000, y: -9000), size: size),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            window.orderBack(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.8))
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(scene.rawValue).png"))
            window.orderOut(nil)
        }
    }

    /// RunLoop alone would never deliver the activation that makes a window key.
    private static func pump(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if let e = NSApplication.shared.nextEvent(matching: .any, until: Date().addingTimeInterval(0.02),
                                                      inMode: .default, dequeue: true) {
                NSApplication.shared.sendEvent(e)
            }
        }
    }

    private static func chrome(shot: String, photo: NSImage?, size: CGSize) {
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApplication.shared.finishLaunching()
        let session = TetherSession.demo(.shooting, photo: photo)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: 120, y: 120), size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = NSHostingView(rootView: TetherRoot(tether: session))
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        pump(1.5)
        print("window is key:", window.isKeyWindow)
        click(window, at: CGPoint(x: 60, y: 88 + 76 / 2))
        pump(0.4)
        print("control: filmstrip click reached SwiftUI:", session.reviewShotID != nil)
        session.reviewShotID = nil
        pump(0.4)
        let spot = CGPoint(x: size.width - 10 - 30 - 30 - 13 - 15, y: window.frame.height - 26)
        print("hit view:", window.contentView?.superview?.hitTest(spot).map { String(describing: type(of: $0)) } ?? "none")
        let before = session.autoReview
        click(window, at: CGPoint(x: size.width - 10 - 30 - 30 - 13 - 15, y: window.frame.height - 26))
        pump(0.4)
        print("autoReview toggled by a click in the title bar:", session.autoReview != before)
        click(window, at: CGPoint(x: size.width - 10 - 30 - 30 - 13 - 15, y: window.frame.height - 26))
        // The window as shown, before the key checks open a review over it.
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", shot]
        try? task.run()
        task.waitUntilExit()
        keys(window, session)
        search(window, size: size, shot: shot)
        extras(session, shot: shot)
        TetherShortcuts.show()
        pump(0.5)
        if let sheet = NSApplication.shared.windows.first(where: { $0.title == "Keyboard Shortcuts" && $0.isVisible }) {
            let t = Process()
            t.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            t.arguments = ["-x", "-o", "-l", "\(sheet.windowNumber)", shot.replacingOccurrences(of: ".png", with: "-keys.png")]
            try? t.run()
            t.waitUntilExit()
            print("shortcut sheet shown:", true)
        } else {
            print("shortcut sheet shown:", false)
        }
        window.orderOut(nil)
    }

    /// A QR card is read back, the client view opens.
    private static func extras(_ session: TetherSession, shot: String) {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data("SKU-4421-B".utf8)
        if let out = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
           let cg = CIContext().createCGImage(out, from: out.extent),
           let read = TetherCodes.read(NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))) {
            print("QR read back:", read)
        } else {
            print("QR read back: nothing")
        }
        TetherClientWindow.toggle(session)
        pump(1.2)
        if let w = NSApplication.shared.windows.first(where: { $0.title == "Client View" && $0.isVisible }) {
            let t = Process()
            t.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            t.arguments = ["-x", "-o", "-l", "\(w.windowNumber)", shot.replacingOccurrences(of: ".png", with: "-client.png")]
            try? t.run()
            t.waitUntilExit()
            print("client view shown:", true)
            w.close()
        }
    }

    /// Typing in the panel's search field leaves only matching settings.
    private static func search(_ window: NSWindow, size: CGSize, shot: String) {
        // The field sits under the histogram at the top of the panel.
        let point = CGPoint(x: size.width - 146, y: window.frame.height - 52 - 136 - 24)
        click(window, at: point)
        pump(0.3)
        for ch in "iso" {
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, characters: String(ch),
                                        charactersIgnoringModifiers: String(ch), isARepeat: false, keyCode: 0) {
                NSApplication.shared.postEvent(e, atStart: false)
            }
            pump(0.1)
        }
        pump(0.4)
        print("search field took the typing:", (window.firstResponder as? NSTextView)?.string ?? "-")
        let t = Process()
        t.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        t.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", shot.replacingOccurrences(of: ".png", with: "-search.png")]
        try? t.run()
        t.waitUntilExit()
    }

    /// Keys rate and step while reviewing, and leave a text field alone.
    private static func keys(_ window: NSWindow, _ session: TetherSession) {
        func press(_ text: String, code: UInt16) {
            guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: text,
                                           charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else { return }
            NSApplication.shared.postEvent(e, atStart: false)
            pump(0.2)
        }
        let first = session.shots[0].id
        session.review(first)
        pump(0.3)
        print("before keys: key window", window.isKeyWindow, "responder", window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil",
              "app active", NSApplication.shared.isActive)
        press("4", code: 21)
        print("key 4 rated the shot:", session.shots[0].rating == 4)
        press("\u{F703}", code: 124)
        print("right arrow moved to the next shot:", session.reviewShotID == session.shots[1].id)
        session.reviewShotID = first
        pump(0.2)
        let count = session.shots.count
        press("\u{7F}", code: 51)
        print("a bare Delete kept the shot:", session.shots.count == count)
        press("\u{1B}", code: 53)
        print("escape closed review:", session.reviewShotID == nil)
        let field = NSTextField(frame: CGRect(x: 0, y: 0, width: 80, height: 20))
        window.contentView?.addSubview(field)
        window.makeFirstResponder(field)
        pump(0.2)
        session.review(first)
        pump(0.2)
        let before = session.shots[0].rating
        window.makeFirstResponder(field)
        pump(0.2)
        press("2", code: 19)
        print("typing in a field left the rating alone:", session.shots[0].rating == before, "field:", field.stringValue)
        field.removeFromSuperview()
    }

    private static func click(_ window: NSWindow, at point: CGPoint) {
        func event(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        }
        // The up goes in the queue first: the title bar may track the press.
        if let up = event(.leftMouseUp) { NSApplication.shared.postEvent(up, atStart: false) }
        if let down = event(.leftMouseDown) { NSApplication.shared.sendEvent(down) }
    }
}
