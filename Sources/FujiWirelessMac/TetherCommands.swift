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
            Button("Take Picture") { tether.shoot() }
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(!isConnected || tether.isShooting || tether.isBlocked)
            Button("Autofocus") { tether.autofocus() }
                .keyboardShortcut("f", modifiers: [.command])
                .disabled(!isConnected || tether.isFocusing || tether.isBlocked)
            Button("Focus Nearer") { tether.nudgeFocus(steps: 2) }
                .keyboardShortcut("[", modifiers: [.command])
                .disabled(!isConnected)
            Button("Focus Farther") { tether.nudgeFocus(steps: -2) }
                .keyboardShortcut("]", modifiers: [.command])
                .disabled(!isConnected)
            Divider()
            Button("Disconnect") { tether.disconnect() }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(!isConnected)
            Divider()
            Button("Format Card…") { tether.formatCard() }.disabled(!isConnected)
            Button("Reset Shooting Menu…") { tether.resetShootingSettings() }.disabled(!isConnected)
            Button("Turn Off Camera…") { tether.turnOffCamera() }.disabled(!isConnected)
            Divider()
            Button("Turn Off Network") { tether.hotspot.stop() }
            Button("Open Save Folder") { NSWorkspace.shared.open(tether.saveFolder) }
                .keyboardShortcut("o", modifiers: [.command, .shift])
            Button("Change Save Folder…") { tether.chooseFolder() }
        }
        CommandGroup(after: .toolbar) {
            ForEach(TetherOverlay.allCases) { overlay in
                Toggle(overlay.label, isOn: Binding(
                    get: { tether.overlays.contains(overlay) },
                    set: { on in
                        if on { tether.overlays.insert(overlay) } else { tether.overlays.remove(overlay) }
                    }))
            }
            Toggle("Show Each Shot After Taking It", isOn: $tether.autoReview)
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
