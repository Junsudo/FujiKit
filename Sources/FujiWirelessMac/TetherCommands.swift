import SwiftUI

/// The menu bar: everything the window does, with its shortcut in plain view.
struct TetherCommands: Commands {
    @ObservedObject var tether: TetherSession

    private var isConnected: Bool {
        if case .connected = tether.phase { return true }
        return false
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {}
        CommandMenu("Camera") {
            Button(tether.isMovie ? (tether.recording == .recording ? "Stop Recording" : "Record") : "Take Picture") { tether.shoot() }
                .keyboardShortcut("k", modifiers: [.command])
                .disabled(!isConnected || tether.isShooting || tether.isBlocked)
            Button("Autofocus") { tether.autofocus() }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                .disabled(!isConnected || tether.isFocusing || tether.isBlocked)
            Button("Focus Nearer") { tether.nudgeFocus(steps: 2) }
                .keyboardShortcut("[", modifiers: [.command])
                .disabled(!isConnected)
            Button("Focus Farther") { tether.nudgeFocus(steps: -2) }
                .keyboardShortcut("]", modifiers: [.command])
                .disabled(!isConnected)
            Divider()
            Button(tether.run == nil ? "Start Sequence" : "Stop Sequence") {
                if tether.run == nil { tether.startSequence() } else { tether.stopSequence() }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(!isConnected)
            Button("Measure White Balance") { tether.measureWhiteBalance() }.disabled(!isConnected)
            Divider()
            Button("Find Star Focus") { tether.findStarFocus() }.disabled(!isConnected)
            Button("Save Star Focus") { tether.saveStarFocus() }.disabled(!isConnected)
            Button("Go to Star Focus") { tether.goToStarFocus() }.disabled(!isConnected || tether.starFocus == nil)
            Divider()
            Toggle("Mac Sets the Camera (PC Priority)", isOn: $tether.lockCamera)
            Divider()
            Button("Disconnect") { tether.disconnect() }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(!isConnected)
            Divider()
            Button("Format Card…") { tether.formatCard() }.disabled(!isConnected)
            Button("Reset Shooting Menu…") { tether.resetShootingSettings() }.disabled(!isConnected)
            Button("Turn Off Camera…") { tether.turnOffCamera() }.disabled(!isConnected)
            Divider()
            Button("Set Camera Clock to This Mac") { tether.syncCameraClock() }.disabled(!isConnected)
            Button("Save Camera Settings…") { tether.backupCamera() }.disabled(!isConnected)
            Button("Restore Camera Settings…") { tether.restoreCamera() }.disabled(!isConnected)
            Divider()
            if !tether.isUSB { Button("Turn Off Network") { tether.hotspot.stop() } }
            Button("Open Save Folder") { NSWorkspace.shared.open(tether.saveFolder) }
                .keyboardShortcut("o", modifiers: [.command, .shift])
            Button("Change Save Folder…") { tether.chooseFolder() }
            Button("New Session…") { tether.newSession() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Button("Copy Rated Shots to Selects") { tether.copySelects() }
            Divider()
            Button("Make Timelapse Movie…") { tether.makeTimelapse() }.disabled(tether.making != nil)
            Button("Merge Focus Stack…") { tether.mergeFocusStack() }.disabled(tether.making != nil)
            Button("Merge Exposures…") { tether.mergeExposures() }.disabled(tether.making != nil)
            Divider()
            Button("Client View") { TetherClientWindow.toggle(tether) }
                .keyboardShortcut("l", modifiers: [.command, .shift])
        }
        CommandGroup(replacing: .help) {
            Button("Keyboard Shortcuts") { TetherShortcuts.show() }
                .keyboardShortcut("/", modifiers: [.command])
        }
        CommandGroup(after: .toolbar) {
            Picker("Work Mode", selection: Binding(get: { tether.workMode }, set: { if let m = $0 { tether.chooseWorkMode(m) } })) {
                ForEach(TetherWorkMode.allCases) { Text($0.label).tag(Optional($0)) }
            }
            Divider()
            ForEach(TetherOverlay.allCases) { overlay in
                Toggle(overlay.label, isOn: Binding(
                    get: { tether.overlays.contains(overlay) },
                    set: { on in
                        if on { tether.overlays.insert(overlay) } else { tether.overlays.remove(overlay) }
                    }))
            }
            Toggle("Show Each Shot After Taking It", isOn: $tether.autoReview)
            Picker("Tab", selection: $tether.tab) {
                Text("Shoot").tag(TetherTab.shoot).keyboardShortcut("1", modifiers: [.command, .option])
                Text("Astro").tag(TetherTab.astro).keyboardShortcut("2", modifiers: [.command, .option])
            }
            Toggle("Astro Mode", isOn: Binding(get: { tether.astro }, set: { tether.setAstro($0) }))
                .keyboardShortcut("a", modifiers: [.command, .shift])
            Toggle("Magnify and Measure Stars", isOn: Binding(get: { tether.loupe }, set: { tether.setLoupe($0) }))
            Divider()
            Button("Zoom Liveview In") { tether.stepZoom(1) }
                .keyboardShortcut("=", modifiers: [.command])
                .disabled(!isConnected)
            Button("Zoom Liveview Out") { tether.stepZoom(-1) }
                .keyboardShortcut("-", modifiers: [.command])
                .disabled(!isConnected)
            Divider()
        }
    }
}
