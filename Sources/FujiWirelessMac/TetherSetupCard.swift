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
                if !hotspot.isOwn { credential("Password", "Your hotspot's") }
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 12).fill(TetherTheme.raised.opacity(0.7)))

            VStack(alignment: .leading, spacing: 14) {
                step(1, "Join this network",
                     "NETWORK SETTING ▸ ACCESS POINT SETTING ▸ MANUAL SETUP ▸ SELECT FROM NETWORK LIST")
                step(2, "Turn on tethering", "CONNECTION MODE ▸ WIRELESS TETHER SHOOTING FIXED")
            }

            lampLegend
            status
        }
    }

    /// What the camera's indicator lamp says during wireless tethering
    /// (SDK manual p. 33).
    private var lampLegend: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("The camera's lamp").font(.system(size: 11, weight: .semibold)).foregroundStyle(TetherTheme.text3)
            lamp(.red, "Blinking red: looking for the network")
            lamp(.orange, "Blinking orange: on the network, waiting for this Mac")
            lamp(.green, "Blinking green: ready to shoot")
            lamp(.red, "Steady red underneath: pictures waiting to be sent")
        }
    }

    private func lamp(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 8) {
            Circle().fill(color.opacity(0.85)).frame(width: 7, height: 7)
            Text(text).font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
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
                    Text("Not connecting? Check that NETWORK SETTING ▸ IP ADDRESS SETTING is AUTO.")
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

/// The USB app's first screen. Nothing to press: it watches the cable.
struct TetherUSBCard: View {
    @ObservedObject var tether: TetherSession
    @State private var waitedLong = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Connect your camera")
                .font(.system(size: 24, weight: .semibold)).foregroundStyle(TetherTheme.text)
            VStack(alignment: .leading, spacing: 12) {
                step(1, "On the camera, set CONNECTION MODE to USB TETHER SHOOTING AUTO.")
                step(2, "Plug in the cable and turn the camera on.")
            }
            if tether.userStopped {
                Button("Connect") { tether.searchAgain() }.buttonStyle(PrimaryButtonStyle())
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Waiting for the camera").font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
                }
                if waitedLong {
                    Text("Still nothing. Quit Photos and Image Capture if they are open: they can hold the camera. A hub or a charge-only cable also hides it.")
                        .font(.system(size: 11)).foregroundStyle(TetherTheme.text3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onAppear { tether.searchInBackground() }
        .task {
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            if !Task.isCancelled { waitedLong = true }
        }
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(n)").font(.system(size: 12, weight: .semibold)).foregroundStyle(TetherTheme.text2)
                .frame(width: 22, height: 22)
                .background(Circle().fill(TetherTheme.control))
            Text(text).font(.system(size: 13)).foregroundStyle(TetherTheme.text)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
        }
    }
}
