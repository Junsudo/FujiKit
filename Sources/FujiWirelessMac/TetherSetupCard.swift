import SwiftUI

/// What to type on the camera, what to do there, and where things stand.
/// Addresses and other plumbing stay out of it: the app deals with those.
struct TetherSetupCard: View {
    @ObservedObject var tether: TetherSession
    @ObservedObject var hotspot: TetherHotspot
    @State private var waitedLong = false

    private var network: String { hotspot.name ?? "your hotspot" }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Connect your camera")
                .font(.system(size: 24, weight: .semibold)).foregroundStyle(TetherTheme.text)
            switch hotspot.status {
            case .ready: ready
            case .checking: progress("Getting ready", "")
            case .starting:
                progress("Getting ready", "Your Mac may ask for its password once. Wi-Fi disconnects until you quit.")
            case .off:
                message("The network is off", "The camera connects through a network made by this Mac.")
                Button("Turn On") { hotspot.start() }.buttonStyle(PrimaryButtonStyle())
            case .failed(let why):
                message("The network didn't start", why)
                Button("Try Again") { hotspot.start() }.buttonStyle(PrimaryButtonStyle())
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
        .task(id: hotspot.status) {
            waitedLong = false
            guard hotspot.status == .ready else { return }
            try? await Task.sleep(nanoseconds: 45_000_000_000)
            if !Task.isCancelled { waitedLong = true }
        }
    }

    private var ready: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .top, spacing: 0) {
                credential("Network", network)
                if hotspot.isOwn {
                    credential("Password", hotspot.isOpen ? "None" : hotspot.password)
                } else {
                    credential("Password", "Your hotspot's")
                }
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 12).fill(TetherTheme.raised.opacity(0.7)))

            VStack(alignment: .leading, spacing: 14) {
                step(1, "Join this network",
                     "NETWORK SETTING ▸ ACCESS POINT SETTING ▸ MANUAL SETUP ▸ SELECT FROM NETWORK LIST")
                step(2, "Turn on tethering", "CONNECTION MODE ▸ WIRELESS TETHER SHOOTING FIXED")
            }

            status
        }
    }

    @ViewBuilder private var status: some View {
        if tether.userStopped {
            Button("Connect") { tether.connect() }
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(hotspot.cameraIP == nil ? "Waiting for the camera" : "Camera found, connecting")
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(TetherTheme.text)
                }
                if waitedLong, hotspot.cameraIP == nil {
                    Text("Camera lamp blinking red? Check the password, and that IP ADDRESS SETTING is AUTO.")
                        .font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if case .failed(let why) = tether.phase {
                    Text(why).font(.system(size: 12)).foregroundStyle(TetherTheme.accent)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func credential(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: 12)).foregroundStyle(TetherTheme.text3)
            Text(value)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(TetherTheme.text)
                .lineLimit(1).minimumScaleFactor(0.6)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func progress(_ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ProgressView().controlSize(.small)
            text(title, detail)
            Spacer(minLength: 0)
        }
    }

    private func message(_ title: String, _ detail: String) -> some View { text(title, detail) }

    private func text(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(TetherTheme.text)
            if !detail.isEmpty {
                Text(detail).font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func step(_ n: Int, _ title: String, _ path: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(n)")
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(TetherTheme.text2)
                .frame(width: 24, height: 24)
                .background(Circle().fill(TetherTheme.control))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 14, weight: .medium)).foregroundStyle(TetherTheme.text)
                Text(path).font(.system(size: 11)).foregroundStyle(TetherTheme.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }
}
