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
            Divider()
            Button("Disconnect") { tether.disconnect() }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(!isConnected)
            Divider()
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
        }
    }
}
