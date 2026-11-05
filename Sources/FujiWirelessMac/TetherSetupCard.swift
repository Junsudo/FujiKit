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
                VStack(alignment: .leading, spacing: 0) {
                    step(1, "Join \u{201C}\(network)\u{201D}", "Camera: Network Setting ▸ Access Point Setting")
                    Rectangle().fill(TetherTheme.line).frame(height: 1).padding(.leading, 36)
                    step(2, "Turn on tethering", "Camera: Connection Mode ▸ Wireless Tether Shooting Fixed")
                    Rectangle().fill(TetherTheme.line).frame(height: 1).padding(.leading, 36)
                    step(3, "Connect when the lamp blinks orange", "Blinking red means it has not joined the network")
                }
                .padding(.horizontal, 12)
                .background(RoundedRectangle(cornerRadius: 10).fill(TetherTheme.raised.opacity(0.55)))
                Button("Connect") { tether.connect() }
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                if case .failed(let why) = tether.phase {
                    Text(why).font(.system(size: 12)).foregroundStyle(TetherTheme.accent)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ipField
            }
        }
        .task { await hotspot.watch() }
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
                if hotspot.isOwn {
                    HStack {
                        Text("Password").font(.system(size: 12)).foregroundStyle(TetherTheme.text3)
                        Spacer()
                        TextField("Enter once to keep it here", text: $hotspot.password)
                            .textFieldStyle(.plain)
                            .multilineTextAlignment(.trailing)
                            .font(.system(size: 14, weight: .medium, design: .monospaced))
                            .foregroundStyle(TetherTheme.text)
                    }
                    .frame(height: 28)
                }
                value("Mac IP", hotspot.ip ?? "–", mono: true)
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 10).fill(TetherTheme.raised.opacity(0.55)))
        case .checking:
            message(spinner: true, "Checking the network", "")
        case .starting:
            message(spinner: true, "Turning on the Mac hotspot",
                    "macOS will ask for your password. Wi-Fi leaves its current network while the hotspot is on.")
        case .off:
            message(spinner: false, "Hotspot is off", "The camera needs a network to join. The Mac can raise its own.")
            actions
        case .failed(let why):
            message(spinner: false, "The hotspot did not start", why)
            actions
        }
    }

    private var actions: some View {
        VStack(spacing: 10) {
            Button("Turn On Hotspot") { hotspot.start() }.buttonStyle(PrimaryButtonStyle())
            Button("Open Sharing Settings") { hotspot.openSettings() }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium)).foregroundStyle(TetherTheme.text2)
        }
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
