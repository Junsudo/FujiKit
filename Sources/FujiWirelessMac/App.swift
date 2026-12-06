import AppKit
import CoreLocation
import Network
import SwiftUI

/// Asks macOS up front for what tethering needs, so no prompt lands mid
/// connection. Both prompts are triggered by using the framework.
@MainActor
final class PermissionsWarmup: ObservableObject {
    private var browser: NWBrowser?
    private var locationManager: CLLocationManager?

    func run() {
        guard TetherLink.current == .wireless else { return }    // USB needs neither prompt
        // Local Network: on macOS 15+ the prompt fires for Bonjour, not for
        // plain TCP unicast, so browse a bogus type long enough for TCC to notice.
        let browser = NWBrowser(for: .bonjour(type: "_ptp._tcp.", domain: nil), using: .init())
        self.browser = browser
        browser.browseResultsChangedHandler = { _, _ in }
        browser.start(queue: .global())
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { browser.cancel() }
        // Location: CoreWLAN only returns the Wi-Fi network's name with it.
        let manager = CLLocationManager()
        locationManager = manager
        manager.requestWhenInUseAuthorization()
    }
}

/// Closing the window quits the app, which closes the camera session.
final class FujiAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct FujiWirelessMacApp: App {
    @NSApplicationDelegateAdaptor(FujiAppDelegate.self) private var appDelegate
    @StateObject private var permissions = PermissionsWarmup()
    @StateObject private var tether: TetherSession

    init() {
        // FUJI_TETHER_DEMO=1: the window as it is with a camera, without one: a real
        // picture as the liveview, made-up settings, nothing sent anywhere.
        if ProcessInfo.processInfo.environment["FUJI_TETHER_DEMO"] != nil
            || Bundle.main.object(forInfoDictionaryKey: "FujiDemo") as? Bool == true {
            let photo = Bundle.main.url(forResource: "demo-liveview", withExtension: "jpg").flatMap { NSImage(contentsOf: $0) }
            _tether = StateObject(wrappedValue: MainActor.assumeIsolated {
                let s = TetherSession.demo(.shooting, photo: photo)
                s.startDemoLive(photo)
                return s
            })
        } else {
            _tether = StateObject(wrappedValue: MainActor.assumeIsolated { TetherSession() })
        }
        if let folder = ProcessInfo.processInfo.environment["FUJI_TETHER_RENDER"] {
            MainActor.assumeIsolated { TetherRender.run(into: folder) }
            exit(0)
        }
    }

    var body: some Scene {
        Window(TetherLink.current.appName, id: "tether") {
            TetherView(tether: tether)
                .task {
                    permissions.run()
                    if let path = ProcessInfo.processInfo.environment["FUJI_TETHER_DRIVE"] { TetherDrive.run(tether, path: path) }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1360, height: 860)
        .commands { TetherCommands(tether: tether) }
    }
}
