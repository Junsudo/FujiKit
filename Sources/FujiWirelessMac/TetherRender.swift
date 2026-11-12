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
        // The picture aids on a real photo, as the pump would draw them.
        if let cg = photo?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            func save(_ image: CGImage?, _ name: String) {
                guard let image else { return }
                try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                    .write(to: dir.appendingPathComponent("aid-\(name).png"))
            }
            save(ProcessedLiveview.applyEffects(cg, zebra: false, peaking: false, falseColor: true), "falsecolor")
            save(ProcessedLiveview.applyEffects(cg, zebra: false, peaking: false, mono: true), "mono")
            save(ProcessedLiveview.turned(cg, quarters: 1), "turned")
            if let p = TetherFalseColor.patch(in: cg, x: 0.5, y: 0.5), p.r > 0, p.b > 0 {
                save(ProcessedLiveview.applyEffects(cg, zebra: false, peaking: false, gain: (p.g / p.r, p.g / p.b)), "neutral")
                print("centre patch", p, "stops", TetherFalseColor.stops(in: cg, x: 0.5, y: 0.5) ?? 0)
            }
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
        tracing = true
        wheel(window, session, size: size)
        tracing = false
        astroTab(window, session, shot: shot)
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

    /// Real wheel events over the exposure dials step their values; over the
    /// picture they do not.
    static var stepped: [(String, Int)] = []
    static var tracing = false
    private static func wheel(_ window: NSWindow, _ session: TetherSession, size: CGSize) {
        var probe = true
        window.orderFrontRegardless()
        pump(0.3)
        func scroll(at point: CGPoint, lines: Int32) {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0) else { return }
            let screen = window.convertPoint(toScreen: point)
            let height = NSScreen.screens.first?.frame.height ?? 0
            cg.location = CGPoint(x: screen.x, y: height - screen.y)
            cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
            cg.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowNumber))
            if let e = NSEvent(cgEvent: cg) { NSApplication.shared.sendEvent(e) }
            if probe { probe = false }
        }
        // Each dial carries its own wheel view; the liveview's is the big one.
        func wheels(_ view: NSView) -> [NSView] {
            (String(describing: type(of: view)).contains("PassThrough") ? [view] : []) + view.subviews.flatMap(wheels)
        }
        let frames = (window.contentView.map(wheels) ?? []).map { $0.convert($0.bounds, to: nil) }
        let dials = frames.filter { $0.height < 100 && $0.width < 140 && $0.minY < 90 }.sorted { $0.minX < $1.minX }
        print("dial wheels found:", dials.count, "shutter options:", session.controls["shutter"]?.options.count ?? 0, "blocked:", session.isBlocked)
        for (i, frame) in dials.enumerated() {
            stepped = []
            scroll(at: CGPoint(x: frame.midX, y: frame.midY), lines: 1)
            pump(0.2)
            scroll(at: CGPoint(x: frame.midX, y: frame.midY), lines: -1)
            pump(0.2)
            print("wheel over dial \(i):", stepped.map { "\($0.0) \($0.1 > 0 ? "+" : "")\($0.1)" }.joined(separator: ", "))
        }
        stepped = []
        scroll(at: CGPoint(x: 300, y: size.height / 2), lines: 1)
        pump(0.2)
        print("wheel over the picture stepped no dial:", stepped.isEmpty)
    }

    /// The Shoot | Astro switch, clicked where it is drawn: the Astro panel
    /// takes the inspector's place, and a click back returns it.
    private static func astroTab(_ window: NSWindow, _ session: TetherSession, shot: String) {
        func find(_ view: NSView) -> NSSegmentedControl? {
            if let s = view as? NSSegmentedControl, (0..<s.segmentCount).contains(where: { s.label(forSegment: $0) == "Astro" }) { return s }
            for sub in view.subviews { if let s = find(sub) { return s } }
            return nil
        }
        guard let root = window.contentView, let control = find(root) else { print("astro tab switch found:", false); return }
        let frame = control.convert(control.bounds, to: nil)
        let half = frame.width / CGFloat(control.segmentCount)
        click(window, at: CGPoint(x: frame.minX + half * 1.5, y: frame.midY))
        pump(0.6)
        print("astro tab opened by a click:", session.tab == .astro)
        let t = Process()
        t.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        t.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", shot.replacingOccurrences(of: ".png", with: "-astro.png")]
        try? t.run()
        t.waitUntilExit()
        click(window, at: CGPoint(x: frame.minX + half * 0.5, y: frame.midY))
        pump(0.4)
        print("shoot tab back by a click:", session.tab == .shoot)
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
        // Found where it is drawn, then clicked there.
        func find(_ view: NSView) -> NSTextField? {
            if let f = view as? NSTextField, f.isEditable, f.placeholderString?.hasPrefix("Search") == true { return f }
            for sub in view.subviews { if let f = find(sub) { return f } }
            return nil
        }
        guard let root = window.contentView, let field = find(root) else { print("search field found:", false); return }
        let frame = field.convert(field.bounds, to: nil)
        click(window, at: CGPoint(x: frame.midX, y: frame.midY))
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
