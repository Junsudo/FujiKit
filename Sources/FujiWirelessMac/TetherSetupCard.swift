import SwiftUI

/// The network first, with its real name and address, then what to do on the
/// camera with those exact values.
struct TetherSetupCard: View {
    @ObservedObject var tether: TetherSession
    @ObservedObject var hotspot: TetherHotspot
    let ipField: AnyView

    private var network: String { hotspot.name ?? "this Mac's network" }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Wireless Tether")
                .font(.system(size: 24, weight: .semibold)).foregroundStyle(TetherTheme.text)
            panel
            if hotspot.status == .ready {
                VStack(alignment: .leading, spacing: 8) {
                    TetherTheme.caption("On the camera")
                    VStack(alignment: .leading, spacing: 0) {
                        step(1, "Join \u{201C}\(network)\u{201D}",
                             "NETWORK SETTING ▸ ACCESS POINT SETTING ▸ MANUAL SETUP ▸ SELECT FROM NETWORK LIST\(passwordNote)")
                        Rectangle().fill(TetherTheme.line).frame(height: 1).padding(.leading, 36)
                        step(2, "Set the IP address to automatic", "NETWORK SETTING ▸ IP ADDRESS SETTING ▸ AUTO")
                        Rectangle().fill(TetherTheme.line).frame(height: 1).padding(.leading, 36)
                        step(3, "Turn on tethering", "CONNECTION MODE ▸ WIRELESS TETHER SHOOTING FIXED")
                    }
                    .padding(.horizontal, 12)
                    .background(RoundedRectangle(cornerRadius: 10).fill(TetherTheme.raised.opacity(0.55)))
                }
                connectRow
                if case .failed(let why) = tether.phase {
                    Text(why).font(.system(size: 12)).foregroundStyle(TetherTheme.accent)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ipField
            }
        }
        .task { await hotspot.watch() }
        // Any network that is up gets searched, and a camera taking an address
        // overrides an earlier Disconnect: nothing is left for the user to press.
        .onChange(of: hotspot.status) { status in
            if status == .ready { tether.searchInBackground() }
        }
        .onChange(of: hotspot.joinEvents) { _ in tether.cameraJoined() }
        .onAppear { if hotspot.status == .ready { tether.searchInBackground() } }
    }

    private var passwordNote: String {
        if hotspot.isOpen { return "" }
        return hotspot.isOwn ? ", with the password above" : ", with the hotspot password"
    }

    /// The app connects by itself; the button only returns after the user
    /// stopped it.
    @ViewBuilder private var connectRow: some View {
        if !tether.userStopped {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Connects by itself when the camera joins")
                    .font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
            }
            .frame(maxWidth: .infinity).frame(height: 40)
        } else {
            Button("Connect") { tether.connect() }
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
        }
    }

    @ViewBuilder private var panel: some View {
        switch hotspot.status {
        case .ready:
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Circle().fill(TetherTheme.good).frame(width: 7, height: 7)
                    Text(hotspot.isOwn ? "Mac hotspot is on" : "On an iPhone hotspot")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(TetherTheme.text2)
                    Spacer()
                    if hotspot.isOwn {
                        Button("Turn off") { hotspot.stop() }
                            .buttonStyle(.plain)
                            .font(.system(size: 12, weight: .medium)).foregroundStyle(TetherTheme.text3)
                    }
                }
                .padding(.bottom, 10)
                value("Network", hotspot.name ?? "Name unavailable")
                if hotspot.isOwn { value("Password", hotspot.isOpen ? "None" : hotspot.password, mono: !hotspot.isOpen) }
                value("Mac IP", hotspot.ip ?? "–", mono: true)
                if hotspot.isOwn { value("Camera IP", hotspot.cameraIP ?? "Not joined yet", mono: hotspot.cameraIP != nil) }
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 10).fill(TetherTheme.raised.opacity(0.55)))
        case .checking:
            message(spinner: true, "Checking the network", "")
        case .starting:
            message(spinner: true, "Turning on the Mac hotspot",
                    "macOS asks for your password the first time. Wi-Fi leaves its current network until the hotspot is off.")
        case .off:
            message(spinner: false, "Hotspot is off", "The camera needs a network to join. The Mac can raise its own.")
            actions
        case .failed(let why):
            message(spinner: false, "The hotspot did not start", why)
            actions
        }
    }

    private var actions: some View {
        Button("Turn On Hotspot") { hotspot.start() }.buttonStyle(PrimaryButtonStyle())
    }

    private func value(_ label: String, _ text: String, mono: Bool = false) -> some View {
        HStack {
            Text(label).font(.system(size: 12)).foregroundStyle(TetherTheme.text3)
            Spacer()
            Text(text)
                .font(.system(size: 14, weight: .medium, design: mono ? .monospaced : .default))
                .foregroundStyle(TetherTheme.text)
                .textSelection(.enabled)
        }
        .frame(height: 28)
    }

    private func message(spinner: Bool, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if spinner { ProgressView().controlSize(.small) }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(TetherTheme.text)
                if !detail.isEmpty {
                    Text(detail).font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func step(_ n: Int, _ title: String, _ path: String) -> some View {
        HStack(spacing: 12) {
            Text("\(n)")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(TetherTheme.text2)
                .frame(width: 24, height: 24)
                .background(Circle().fill(TetherTheme.control))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(TetherTheme.text)
                Text(path).font(.system(size: 11)).foregroundStyle(TetherTheme.text3)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 10)
    }
}
