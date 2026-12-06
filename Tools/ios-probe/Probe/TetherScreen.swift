import FujiPTP
import SwiftUI
import UIKit

/// The tether app's one screen. Landscape first: the picture in the middle,
/// status and menus on the left rail, exposure and the shutter on the right,
/// as a camera is held. Portrait stacks the same parts.
struct TetherScreen: View {
    @ObservedObject var t: TetherTest
    @State private var showSettings = false
    @State private var showGallery = false
    @State private var openNewest = false
    /// The setting whose values are open in the strip above the bottom bar.
    @State private var editing: TetherTest.Setting?
    /// A setting on one of the later pages, by XSDKControl id.
    @State private var editingControl: String?

    private func closeOverlays() -> Bool {
        guard editing != nil || editingControl != nil || t.showMonitorSettings else { return false }
        withAnimation(.easeOut(duration: 0.15)) { editing = nil; editingControl = nil; t.showMonitorSettings = false }
        return true
    }
    @Environment(\.scenePhase) private var phase

    var body: some View {
        GeometryReader { g in
            let landscape = g.size.width > g.size.height
            ZStack {
                Color.black.ignoresSafeArea()
                if t.connected {
                    // As an HDMI field monitor (Blackmagic Video Assist, Atomos): a status
                    // bar across the top and the camera's exposure values across the
                    // bottom, both the full width; the picture between them, never under
                    // them; the side margins left by a 4:3 picture hold the controls, focus
                    // on the left and the shutter on the right. A tapped value opens a
                    // vertical dial right above it (Atomos camera control).
                    if landscape && t.showMonitorSettings {
                        HStack { Spacer(); MonitorPanel(t: t).padding(.vertical, 10).padding(.trailing, 104) }
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                            .zIndex(2)
                    }
                    if landscape {
                        // The picture fills the screen's height, centred, edge to edge; the
                        // side columns lie over its edges where the 4:3 frame leaves room.
                        // Only their controls keep to the safe area (Dynamic Island, the
                        // rounded corners, the home indicator).
                        // In landscape iOS insets both sides by the Dynamic Island's depth
                        // (68 pt here) for their whole height. Only the island itself needs
                        // avoiding: it sits mid-height on one edge. Things level with it
                        // clear it; things above and below only clear the rounded corners.
                        let island = Island.side(), deep = max(g.safeAreaInsets.leading, g.safeAreaInsets.trailing)
                        let leftMid: CGFloat = island == .left ? deep : Island.corner
                        let rightMid: CGFloat = island == .right ? deep : Island.corner
                        // Room for the widest block (two columns, with MF), always: switching
                        // MF on and off then changes the tiles, never the picture.
                        let block: CGFloat = 156
                        // The picture sits between the setting tiles and the shutter
                        // column, touching neither, at the full height that leaves.
                        HStack(spacing: 0) {
                            Color.clear.frame(width: leftMid + block + 10)
                            Viewfinder(t: t, closeOverlays: closeOverlays)
                                .overlay(alignment: .bottomLeading) { if t.display == 0 { MonitorOverlay(t: t).padding(10).padding(.bottom, g.safeAreaInsets.bottom) } }
                            Color.clear.frame(width: rightMid + 84 + 6)
                        }
                        .ignoresSafeArea()
                        HStack(spacing: 0) {
                            VStack(alignment: .leading, spacing: 8) {
                                RailStatus(t: t).padding(.top, 12).padding(.leading, Island.corner + 6)
                                Spacer(minLength: 6)
                                VStack(spacing: 6) {
                                    // Without MF the six settings run down the margin in one column;
                                    // with it they pair up to make room for the focus control.
                                    SettingPager(t: t, editing: $editing, editingControl: $editingControl)
                                    if t.exposure.isManualFocus { RailFocus(t: t) }
                                }
                                // As wide as the values need: one column narrow, two with MF.
                                .frame(width: t.exposure.isManualFocus ? 156 : 96)
                                .padding(.leading, leftMid)
                                Spacer(minLength: 8)
                            }
                            Spacer()
                            VStack {
                                RailPower(t: t, settings: { showSettings = true }).padding(.top, 12)
                                Spacer(minLength: 8)
                                ShutterColumn(t: t, gallery: { openNewest = true; showGallery = true }, close: { _ = closeOverlays() })
                                Spacer(minLength: 8)
                            }
                            .frame(width: 84)
                            .padding(.trailing, rightMid)
                        }

                        .padding(.bottom, g.safeAreaInsets.bottom)
                        .ignoresSafeArea()
                    }
                    VStack(spacing: 0) {
                        if !landscape { StatusBar(t: t, compact: true, settings: { showSettings = true }) }
                        if landscape {
                            Spacer()
                        } else {
                            Viewfinder(t: t, closeOverlays: closeOverlays)
                                .overlay(alignment: .bottomLeading) { if t.display == 0 { MonitorOverlay(t: t).padding(10) } }
                            Spacer(minLength: 8)
                            if t.exposure.isManualFocus {
                                FocusSlider(t: t, vertical: false).frame(height: 64).padding(.horizontal, 20).padding(.bottom, 8)
                            }
                            ShutterRow(t: t, gallery: { openNewest = true; showGallery = true }).padding(.bottom, 14)
                        }
                        if !landscape { ExposureBar(t: t, editing: $editing, compact: true) }
                    }
                    .animation(.easeOut(duration: 0.15), value: editing)
                    .ignoresSafeArea(edges: landscape ? [.top, .bottom] : [])
                } else {
                    ConnectCard(t: t)
                    VStack { Spacer(); HStack { Spacer(); IconButton(symbol: "gearshape") { showSettings = true }.padding(16) } }
                }
            }
            .overlayPreferenceValue(ParamAnchors.self) { anchors in
                GeometryReader { proxy in
                    // Landscape: the tiles sit in a paging view, whose children's
                    // positions do not reach out here, so the dial goes right of the
                    // tile block at mid-height. Portrait: above the tapped value.
                    let island = Island.side(), deep = max(g.safeAreaInsets.leading, g.safeAreaInsets.trailing)
                    let blockRight = (island == .left ? deep : Island.corner) + (t.exposure.isManualFocus ? 156 : 96) - g.safeAreaInsets.leading
                    if t.connected, let id = editingControl {
                        ControlWheel(t: t, id: id)
                            .frame(width: 170)
                            .position(CGPoint(x: blockRight + 10 + 85, y: proxy.size.height / 2))
                    } else if t.connected, let e = editing {
                        ValueWheel(t: t, setting: e, close: { editing = nil })
                            .frame(width: 140)
                            .position(landscape
                                      ? CGPoint(x: blockRight + 10 + 70, y: proxy.size.height / 2)
                                      : anchors[e.rawValue].map { a -> CGPoint in let r = proxy[a]; return CGPoint(x: min(max(r.midX, 76), proxy.size.width - 76), y: r.minY - 8 - 120) }
                                        ?? CGPoint(x: proxy.size.width / 2, y: proxy.size.height / 2))
                            .transition(.opacity)
                    }
                }
            }
            .animation(.easeOut(duration: 0.15), value: editing)
            .animation(.easeOut(duration: 0.15), value: editingControl)
        }
        // One thing open at a time: a dial or the monitor panel.
        .onChange(of: editing) { _, e in if e != nil { editingControl = nil; t.showMonitorSettings = false } }
        .onChange(of: editingControl) { _, c in if c != nil { editing = nil; t.showMonitorSettings = false } }
        .onChange(of: t.showMonitorSettings) { _, on in if on { editing = nil; editingControl = nil } }
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $showSettings) { SettingsSheet(t: t) }
        // One full-screen cover for pictures: the grid, or straight to the newest
        // one from the thumbnail by the shutter. A second sheet stacked on the
        // grid is what made picking a picture misbehave.
        .fullScreenCover(isPresented: $showGallery) { GallerySheet(t: t, openNewest: openNewest) }
        .onChange(of: t.connected) { _, c in if !c { editing = nil } }
        .onChange(of: t.renderEditing) { _, e in editing = e }
        // Once connected the screen is a monitor: landscape only. Back to any
        // orientation when the session ends.
        .onChange(of: t.connected) { _, c in Orientation.lock(c ? .landscape : .all) }
        .onAppear { if t.connected { Orientation.lock(.landscape) } }
        // Leaving the screen closes the session, so the camera is never left
        // holding an open session.
        // Leaving the app keeps the session: iOS suspends the app but the link
        // usually survives; a transfer in progress gets the time iOS allows.
        // Back in front, the session is checked and reopened if it died.
        .onChange(of: phase) { _, p in
            if p == .background { t.enteredBackground() }
            if p == .active { t.returnedToForeground() }
        }
    }
}

// MARK: - Strips

private struct ParamAnchors: PreferenceKey {
    static let defaultValue: [String: Anchor<CGRect>] = [:]
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

/// Top: who is connected and how, what is happening, power and settings.
private struct StatusBar: View {
    @ObservedObject var t: TetherTest
    let compact: Bool
    let settings: () -> Void
    var body: some View {
        VStack(spacing: 4) {
        ZStack {
            HStack(spacing: 12) {
                Circle().fill(Theme.ok).frame(width: 7, height: 7)
                Text(t.status).font(.system(size: 16, weight: .semibold))
                Image(systemName: t.link == .usb ? "cable.connector" : "personalhotspot").font(.system(size: 16)).foregroundStyle(Theme.secondary)
                if t.live { Text(String(format: "%.0f fps", t.fps)).font(.system(size: 15).monospacedDigit()).foregroundStyle(Theme.secondary) }
                Spacer()
                if let b = t.battery {
                    Label("\(b)%", systemImage: b > 60 ? "battery.75percent" : b > 25 ? "battery.50percent" : "battery.25percent")
                        .font(.system(size: 16).monospacedDigit()).foregroundStyle(b > 25 ? Color.white.opacity(0.8) : Theme.bad)
                }
                Button(action: settings) { Image(systemName: "slider.horizontal.3").font(.system(size: 20)).frame(width: 40, height: 34) }
                    .buttonStyle(.plain).foregroundStyle(.white)
            }
            // The middle carries what is happening now, as the monitors put timecode
            // there; on a narrow screen it takes a line of its own.
            if !compact { activity }
        }
            if compact { activity }
        }
        .padding(.horizontal, 18).padding(.vertical, 8)
        .background(Bar.background.ignoresSafeArea(edges: [.horizontal, .top]))
    }

    private var activity: some View {
            Group {
                if let tr = t.transfer {
                    Label(tr, systemImage: "arrow.down.circle").foregroundStyle(Theme.accent)
                } else if let s = t.shots.first {
                    Text("\(t.shots.count)  ·  \(s.name)").foregroundStyle(.white)
                }
            }
            .font(.system(size: 18, weight: .semibold, design: .rounded).monospacedDigit())
    }
}

/// Portrait: last picture, shutter, liveview switch in one row.
private struct ShutterRow: View {
    @ObservedObject var t: TetherTest
    let gallery: () -> Void
    var body: some View {
        HStack {
            LastShotButton(t: t, open: gallery).frame(width: 56, height: 42)
            Spacer()
            ShutterButton(t: t)
            Spacer()
            VStack(spacing: 6) { ToolsMenu(t: t); CameraZoomButton(t: t) }.frame(width: 56)
            LiveToggle(t: t).frame(width: 56)
        }
        .padding(.horizontal, 28)
    }
}

/// Bottom: the exposure values, evenly across, each a large value under a small label.
private struct ExposureBar: View {
    @ObservedObject var t: TetherTest
    @Binding var editing: TetherTest.Setting?
    let compact: Bool
    var body: some View {
        let e = t.exposure
        HStack(spacing: 0) {
            Param(s: .ae, value: TetherTest.aeLabel(e.ae), editing: $editing, available: !e.aes.isEmpty)
            Param(s: .shutter, value: TetherTest.label(.shutter, e.shutter), editing: $editing, available: e.shutterFree && !e.shutters.isEmpty)
            Param(s: .aperture, value: TetherTest.label(.aperture, e.aperture), editing: $editing, available: e.apertureFree && !e.apertures.isEmpty)
            Param(s: .iso, value: TetherTest.label(.iso, e.iso), editing: $editing, available: !e.isos.isEmpty)
            Param(s: .ev, value: (e.ae == 1 && e.meter != nil ? TetherTest.label(.ev, e.meter) : TetherTest.label(.ev, e.ev)), editing: $editing, available: !e.evs.isEmpty)
            Param(s: .focus, value: TetherTest.label(.focus, e.focus), editing: $editing, available: !e.focuses.isEmpty)
        }
        .padding(.horizontal, compact ? 4 : 12)
        .padding(.top, 2).padding(.bottom, 6)
        .background(Bar.background.ignoresSafeArea(edges: [.horizontal, .bottom]))
    }
}

/// Landscape, top of the left margin: the camera, the link, the frame rate.
private struct RailStatus: View {
    @ObservedObject var t: TetherTest
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle().fill(Theme.ok).frame(width: 7, height: 7)
                Text(t.status).font(.system(size: 14, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.7)
            }
            HStack(spacing: 8) {
                Image(systemName: t.link == .usb ? "cable.connector" : "personalhotspot")
                Text(t.link == .usb ? "USB" : "Wi-Fi")
                if t.live { Text(String(format: "%.0f fps", t.fps)).monospacedDigit() }
            }
            .font(.system(size: 12)).foregroundStyle(Theme.secondary)
            // The last picture or the one arriving, kept off the picture.
            if let tr = t.transfer {
                Label(tr, systemImage: "arrow.down.circle").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.accent)
                    .lineLimit(1)
            } else if let s = t.shots.first {
                Label("\(t.shots.count) · \(s.name)", systemImage: "photo").font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.8)).lineLimit(1)
            }
            Label("Display: " + TetherTest.displayNames[min(2, max(0, t.display))], systemImage: "rectangle.on.rectangle")
                .font(.system(size: 11)).foregroundStyle(t.display == 0 ? Theme.secondary : Theme.accent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        // Tapped, as a camera's DISP button: everything, focus frames only, the bare picture.
        .onTapGesture { Haptics.tick(); withAnimation(.easeOut(duration: 0.15)) { t.display = (t.display + 1) % 3 } }
    }
}

/// Landscape, top of the right margin: battery and settings.
private struct RailPower: View {
    @ObservedObject var t: TetherTest
    let settings: () -> Void
    var body: some View {
        VStack(spacing: 10) {
            Button(action: settings) { Image(systemName: "slider.horizontal.3").font(.system(size: 20)).frame(width: 44, height: 36) }
                .buttonStyle(.plain).foregroundStyle(.white)
            if let b = t.battery {
                VStack(spacing: 1) {
                    Image(systemName: b > 60 ? "battery.75percent" : b > 25 ? "battery.50percent" : "battery.25percent").font(.system(size: 15))
                    Text("\(b)%").font(.system(size: 12).monospacedDigit())
                }
                .foregroundStyle(b > 25 ? Color.white.opacity(0.75) : Theme.bad)
            }
        }
    }
}

/// Over the bottom of the picture: a transfer in progress, or how many have arrived.
private struct ActivityPill: View {
    @ObservedObject var t: TetherTest
    var body: some View {
        Group {
            if let tr = t.transfer {
                Label(tr, systemImage: "arrow.down.circle").foregroundStyle(Theme.accent)
            } else if let s = t.shots.first {
                Text("\(t.shots.count)  ·  \(s.name)").foregroundStyle(.white.opacity(0.85))
            }
        }
        .font(.system(size: 13, weight: .semibold, design: .rounded).monospacedDigit())
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Bar.background.clipShape(Capsule()))
        .opacity(t.transfer == nil && t.shots.isEmpty ? 0 : 1)
        .allowsHitTesting(false)
    }
}

/// Swipe left and right through pages of settings: exposure first, then the
/// camera's picture, tone, look and focus settings.
private struct SettingPager: View {
    @ObservedObject var t: TetherTest
    @Binding var editing: TetherTest.Setting?
    @Binding var editingControl: String?
    @State private var page = 0
    var body: some View {
        let mf = t.exposure.isManualFocus
        let count = TetherTest.pages.count + 1
        VStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 3) {
                Text(page == 0 ? "EXPOSURE" : TetherTest.pages[page - 1].title)
                    .font(.system(size: 10, weight: .bold)).tracking(1).foregroundStyle(Theme.accent)
                    .lineLimit(1).fixedSize()
                HStack(spacing: 4) {
                    ForEach(0..<count, id: \.self) { i in
                        Circle().fill(i == page ? Color.white : Color.white.opacity(0.3)).frame(width: 5, height: 5)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            TabView(selection: $page) {
                SettingTiles(t: t, editing: $editing, columns: mf ? 2 : 1).tag(0)
                ForEach(Array(TetherTest.pages.enumerated()), id: \.offset) { i, p in
                    ControlTiles(t: t, ids: p.ids, editing: $editingControl, columns: mf ? 2 : 1).tag(i + 1)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .frame(height: mf ? 3 * 59 + 2 : 6 * 49 + 5)
        }
        .onChange(of: page) { _, p in
            editing = nil; editingControl = nil
            // Read again only what is not there yet; the rest came at connect.
            if p > 0 { t.readControls(TetherTest.pages[p - 1].ids.filter { t.controls[$0] == nil }) }
        }
    }
}

/// Names short enough for a tile; the camera's own titles run long.
enum TileTitle {
    static let short: [String: String] = [
        "kelvin": "KELVIN", "film": "FILM", "metering": "METER", "drive": "DRIVE",
        "highlight": "HIGHLIGHT", "shadow": "SHADOW", "sharpness": "SHARP", "clarity": "CLARITY",
        "grain": "GRAIN", "chrome": "CHROME", "chromeblue": "FX BLUE", "skin": "SKIN",
        "imageformat": "FORMAT", "imagesize": "SIZE", "frame": "FRAME", "size": "SIZE", "afmode": "AF MODE", "afsize": "AF SIZE",
        "subject": "SUBJECT", "face": "FACE", "eyeaf": "EYE AF", "mfassist": "MF ASSIST", "focuspoints": "POINTS",
    ]
    static func of(_ id: String, _ fallback: String?) -> String { short[id] ?? fallback ?? id.uppercased() }
}

/// A page of camera settings by XSDKControl id, in the same joined grid.
private struct ControlTiles: View {
    @ObservedObject var t: TetherTest
    let ids: [String]
    @Binding var editing: String?
    var columns = 2
    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 1), count: columns), spacing: 1) {
            ForEach(ids, id: \.self) { id in
                let c = TetherTest.control(id)
                let v = t.controls[id]
                let on = editing == id
                let available = !(v?.options.isEmpty ?? true)
                Button { editing = on ? nil : id } label: {
                    let title = Text(TileTitle.of(id, c?.title)).font(.system(size: 10, weight: .semibold)).tracking(1)
                        .foregroundStyle(on ? Theme.accent : Color.white.opacity(0.5)).lineLimit(1).minimumScaleFactor(0.6)
                    // Outside K the camera gives no colour temperature: the last RAF's, worked out from its gains.
                    let shown = v?.value.map { c?.label($0) ?? "\($0)" } ?? (id == "kelvin" ? t.shotKelvin.map { "≈\($0) K" } : nil)
                    let number = Text(shown ?? "—")
                        .font(.system(size: 20, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(on ? Theme.accent : (available ? .white : Color.white.opacity(0.35)))
                        .lineLimit(1).minimumScaleFactor(0.4)
                    VStack(alignment: .leading, spacing: 2) { title; number }
                    .frame(maxWidth: .infinity, minHeight: columns == 1 ? 48 : 58, alignment: .leading)
                    .padding(.horizontal, 10)
                    .background(on ? Color(red: 0.24, green: 0.18, blue: 0.08).opacity(0.9) : Color(white: 0.09).opacity(0.82), ignoresSafeAreaEdges: [])
                    .overlay(alignment: .leading) { if on { Rectangle().fill(Theme.accent).frame(width: 3) } }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!available)
                .anchorPreference(key: ParamAnchors.self, value: .bounds) { ["c." + id: $0] }
            }
        }
        .background(Color.white.opacity(0.14), ignoresSafeAreaEdges: [])
        .overlay(Rectangle().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
    }
}

/// The values of one camera setting, as the exposure dial.
private struct ControlWheel: View {
    @ObservedObject var t: TetherTest
    let id: String
    var body: some View {
        let c = TetherTest.control(id)
        let v = t.controls[id]
        let options = v?.options ?? []
        if id == "kelvin" {
            VStack(spacing: 0) {
                KelvinBar(kelvin: v?.value ?? t.shotKelvin, estimated: v?.value == nil)
                if !options.isEmpty { wheel(label: { c?.label($0) ?? "\($0)" }, v: v) }
            }
            .background(Panel.background)
        } else if options.count <= 4 {
            Segments(options: options, current: v?.value, label: { c?.label($0) ?? "\($0)" },
                     note: v?.value.flatMap { Describe.text(id, $0) }) { Haptics.tick(); t.setControl(id, $0) }
        } else {
            wheel(label: { c?.label($0) ?? "\($0)" }, v: v)
        }
    }
    @State private var passing: Int?
    @ViewBuilder private func wheel(label: @escaping (Int) -> String, v: TetherTest.ControlValue?) -> some View {
        VStack(spacing: 0) {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    ForEach(v?.options ?? [], id: \.self) { o in
                        Button { Haptics.tick(); t.setControl(id, o) } label: {
                            HStack(spacing: 8) {
                                Rectangle().fill(o == v?.value ? Theme.accent : Color.white.opacity(0.45)).frame(width: o == v?.value ? 14 : 8, height: 1.5)
                                Text(label(o))
                                    .font(.system(size: 17, weight: o == v?.value ? .bold : .regular, design: .rounded).monospacedDigit())
                                    .foregroundStyle(o == v?.value ? Theme.accent : .white).lineLimit(1).minimumScaleFactor(0.5)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 12).frame(height: 38)
                            .background(o == v?.value ? Color.white.opacity(0.08) : .clear)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).id(o)
                    }
                }
                .padding(.vertical, 6)
                .scrollTargetLayout()
            }
            .frame(height: 240)
            // A tick each time a value passes the middle, as a dial's detent.
            .scrollPosition(id: $passing, anchor: .center)
            .onChange(of: passing) { old, new in if old != nil, new != nil { Haptics.tick() } }
            .onAppear { if let c = v?.value { proxy.scrollTo(c, anchor: .center) } }
        }
        if let note = v?.value.flatMap({ Describe.text(id, $0) }) { NoteLine(text: note) }
        }
        .background(Panel.background)
        .overlay(Rectangle().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
    }
}

/// Landscape: the six settings as tiles, two across.
private struct SettingTiles: View {
    @ObservedObject var t: TetherTest
    @Binding var editing: TetherTest.Setting?
    var columns = 2
    var body: some View {
        let e = t.exposure
        // One block of cells joined by hairlines, as a monitor's settings grid.
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 1), count: columns), spacing: 1) {
            Tile(s: .ae, value: TetherTest.aeLabel(e.ae), editing: $editing, available: !e.aes.isEmpty, wide: columns == 1)
            Tile(s: .focus, value: TetherTest.label(.focus, e.focus), editing: $editing, available: !e.focuses.isEmpty, wide: columns == 1)
            Tile(s: .shutter, value: TetherTest.label(.shutter, e.shutter), editing: $editing, available: e.shutterFree && !e.shutters.isEmpty, wide: columns == 1)
            Tile(s: .aperture, value: TetherTest.label(.aperture, e.aperture), editing: $editing, available: e.apertureFree && !e.apertures.isEmpty, wide: columns == 1)
            Tile(s: .iso, value: TetherTest.label(.iso, e.iso), editing: $editing, available: !e.isos.isEmpty, wide: columns == 1)
            Tile(s: .ev, value: (e.ae == 1 && e.meter != nil ? TetherTest.label(.ev, e.meter) : TetherTest.label(.ev, e.ev)), editing: $editing, available: !e.evs.isEmpty, wide: columns == 1)
        }
        // A Color background beside the safe area runs into it unless told not to.
        .background(Color.white.opacity(0.14), ignoresSafeAreaEdges: [])
        .overlay(Rectangle().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
    }
}

private struct Tile: View {
    let s: TetherTest.Setting
    let value: String
    @Binding var editing: TetherTest.Setting?
    let available: Bool
    /// One column: label left, value right, on one line.
    var wide = false
    var body: some View {
        let on = editing == s
        let title = Text(Param.title(s)).font(.system(size: 10, weight: .semibold)).tracking(1)
            .foregroundStyle(on ? Theme.accent : Color.white.opacity(0.5)).lineLimit(1).minimumScaleFactor(0.6)
        let number = Text(value).font(.system(size: 22, weight: .semibold, design: .rounded).monospacedDigit())
            .foregroundStyle(on ? Theme.accent : (available ? .white : Color.white.opacity(0.35)))
            .lineLimit(1).minimumScaleFactor(0.4)
        Button { editing = on ? nil : s } label: {
            // Same inside whether in one column or two: label over value.
            VStack(alignment: .leading, spacing: 2) { title; number }
            .frame(maxWidth: .infinity, minHeight: wide ? 48 : 58, alignment: .leading)
            .padding(.horizontal, 10)
            .background(on ? Color(red: 0.24, green: 0.18, blue: 0.08).opacity(0.9) : Color(white: 0.09).opacity(0.82), ignoresSafeAreaEdges: [])
            .overlay(alignment: .leading) { if on { Rectangle().fill(Theme.accent).frame(width: 3) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!available)
        .anchorPreference(key: ParamAnchors.self, value: .bounds) { [s.rawValue: $0] }
    }
}

private struct Param: View {
    let s: TetherTest.Setting
    let value: String
    @Binding var editing: TetherTest.Setting?
    let available: Bool
    var body: some View {
        let on = editing == s
        Button { editing = on ? nil : s } label: {
            VStack(spacing: 0) {
                Text(title).font(.system(size: 10, weight: .semibold)).tracking(1.1)
                    .foregroundStyle(on ? Theme.accent : Color.white.opacity(0.5))
                Text(value).font(.system(size: 25, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(on ? Theme.accent : (available ? .white : Color.white.opacity(0.35)))
                    .lineLimit(1).minimumScaleFactor(0.6)
                Capsule().fill(on ? Theme.accent : .clear).frame(width: 26, height: 2).padding(.top, 1)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!available)
        .anchorPreference(key: ParamAnchors.self, value: .bounds) { [s.rawValue: $0] }
    }
    private var title: String { Param.title(s) }
    static func title(_ s: TetherTest.Setting) -> String {
        switch s { case .ae: return "MODE"; case .shutter: return "SHUTTER"; case .aperture: return "IRIS"
        case .iso: return "ISO"; case .ev: return "EV"; case .focus: return "FOCUS" }
    }
}

/// A vertical dial over the tapped value: the camera's values on a tick scale,
/// the current one centred and lit; tap one to set it.
private struct ValueWheel: View {
    @ObservedObject var t: TetherTest
    let setting: TetherTest.Setting
    let close: () -> Void
    @State private var passing: Int?
    var body: some View {
        let options = values
        let current = currentValue
        if options.count <= 4 {
            Segments(options: options, current: current, label: { TetherTest.label(setting, $0) },
                     note: current.flatMap { Describe.text(setting.describeID, $0) }) { Haptics.tick(); t.set(setting, $0) }
        } else {
        VStack(spacing: 0) {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    ForEach(options, id: \.self) { v in
                        Button { Haptics.tick(); t.set(setting, v) } label: {
                            HStack(spacing: 8) {
                                Rectangle().fill(v == current ? Theme.accent : Color.white.opacity(0.45)).frame(width: v == current ? 14 : 8, height: 1.5)
                                Text(TetherTest.label(setting, v))
                                    .font(.system(size: 19, weight: v == current ? .bold : .regular, design: .rounded).monospacedDigit())
                                    .foregroundStyle(v == current ? Theme.accent : .white)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 12).frame(height: 40)
                            .background(v == current ? Color.white.opacity(0.08) : .clear)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(v)
                    }
                }
                .padding(.vertical, 6)
                .scrollTargetLayout()
            }
            .frame(height: 240)
            .scrollPosition(id: $passing, anchor: .center)
            .onChange(of: passing) { old, new in if old != nil, new != nil { Haptics.tick() } }
            .onAppear { if let c = current { proxy.scrollTo(c, anchor: .center) } }
            .onChange(of: current) { _, c in if let c { withAnimation { proxy.scrollTo(c, anchor: .center) } } }
        }
        if let note = current.flatMap({ Describe.text(setting.describeID, $0) }) { NoteLine(text: note) }
        }
        .background(Panel.background)
        .overlay(Rectangle().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
        }
    }
    private var values: [Int] {
        let e = t.exposure
        switch setting {
        case .shutter: return e.shutters.sorted { $0 > $1 }      // slow at the top, fast below
        case .aperture: return e.apertures.sorted()
        case .iso: return e.isos.sorted { abs($0) < abs($1) }
        case .ev: return e.evs.sorted { $0 > $1 }
        case .ae: return e.aes
        case .focus: return e.focuses
        }
    }
    private var currentValue: Int? {
        let e = t.exposure
        switch setting {
        case .shutter: return e.shutter; case .aperture: return e.aperture; case .iso: return e.iso
        case .ev: return e.ev; case .ae: return e.ae; case .focus: return e.focus
        }
    }
}

/// The right edge: liveview switch above, the shutter in the middle, the last
/// picture below, over the picture as on a camera's own screen.
private struct ShutterColumn: View {
    @ObservedObject var t: TetherTest
    let gallery: () -> Void
    var close: () -> Void = {}
    var body: some View {
        VStack(spacing: 14) {
            ToolsMenu(t: t)
            CameraZoomButton(t: t)
            LiveToggle(t: t)
            ShutterButton(t: t, close: close)
            LastShotButton(t: t, open: gallery).frame(width: 52, height: 40)
        }
        .frame(maxHeight: .infinity)
    }
}

// MARK: - Theme

enum Theme {
    static let background = Color(red: 0.055, green: 0.055, blue: 0.06)
    static let panel = Color(white: 0.11)
    static let panelHigh = Color(white: 0.16)
    static let line = Color(white: 0.22)
    static let accent = Color(red: 1.0, green: 0.72, blue: 0.26)
    static let secondary = Color(white: 0.58)
    static let ok = Color(red: 0.36, green: 0.84, blue: 0.47)
    static let bad = Color(red: 1.0, green: 0.36, blue: 0.33)
}

// MARK: - Controls

private struct ShutterButton: View {
    @ObservedObject var t: TetherTest
    /// Any open dial or panel goes away first: the shutter always means the picture.
    var close: () -> Void = {}
    var body: some View {
        Button { close(); Haptics.shutter(); t.shoot() } label: {
            ZStack {
                Circle().strokeBorder(Color.white.opacity(t.connected ? 0.9 : 0.3), lineWidth: 3)
                Circle().fill(Color.white.opacity(t.connected ? 0.92 : 0.25)).padding(7)
                if t.transfer != nil || t.shutterPending { ProgressView().tint(.black) }
            }
            .frame(width: 74, height: 74)
        }
        .buttonStyle(.plain)
        .disabled(!t.connected)
        .opacity(t.transfer != nil ? 0.6 : 1)
        .accessibilityLabel("Shutter")
    }
}

private struct LastShotButton: View {
    @ObservedObject var t: TetherTest
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            Group {
                if let th = t.shots.first?.thumb { Image(uiImage: th).resizable().scaledToFill() }
                else { Theme.panelHigh.overlay(Image(systemName: "photo.on.rectangle").foregroundStyle(Theme.secondary)) }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.line, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(t.shots.isEmpty)
    }
}

private struct LiveToggle: View {
    @ObservedObject var t: TetherTest
    var body: some View {
        Button { t.toggleLive() } label: {
            Label(t.live ? "Live" : "Live off", systemImage: t.live ? "video.fill" : "video.slash")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(t.live ? Theme.accent : Theme.secondary)
        }
        .buttonStyle(.plain)
        .disabled(!t.connected)
        .opacity(t.connected ? 1 : 0.4)
    }
}

struct IconButton: View {
    let symbol: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 17, weight: .medium))
                .frame(width: 40, height: 40)
                .background(Theme.panelHigh, in: Circle())
                .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Viewfinder

/// The picture at its own aspect ratio, so taps and the AF frame use the
/// picture's own coordinates. Disconnected, it holds the connect card.
private struct Viewfinder: View {
    @ObservedObject var t: TetherTest
    /// Closes an open dial or panel; true when there was one. A tap on the
    /// picture then only closes it, and does not focus.
    var closeOverlays: () -> Bool = { false }
    /// Pinch to enlarge the picture here, drag to move around it, double tap
    /// to go back to the whole frame. Taps still focus where the finger is.
    @State private var zoom: CGFloat = 1
    @State private var zoomBase: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var panBase: CGSize = .zero

    var body: some View {
        ZStack {
            Color.black
            if t.connected {
                GeometryReader { g in
                    let size = g.size
                    ZStack {
                        if t.live {
                            LivePicture(frame: t.liveFrame, sharp: zoom > 1.01)
                        } else {
                            Color.black.overlay(Text(t.live ? "Waiting for liveview…" : "Liveview off").font(.system(size: 13)).foregroundStyle(Theme.secondary))
                        }
                        if t.display < 2, let box = t.afBox, let cells = AFFrame.cells(size: t.afSize) {
                            // Sized in AF grid cells (812 of the sensor's 11648 x 8736 px).
                            let pt = FujiAFGrid.point(h: box.h, v: box.v, aspect: t.frameAspect, pitch: t.afPitch)
                            let cell = FujiAFGrid.cellSize(aspect: t.frameAspect, pitch: t.afPitch)
                            RoundedRectangle(cornerRadius: 2)
                                .strokeBorder(afColor, lineWidth: 2 / zoom)
                                .frame(width: cells.w * cell.w * size.width, height: cells.h * cell.h * size.height)
                                .position(x: pt.x * size.width, y: pt.y * size.height)
                                .allowsHitTesting(false)
                        }
                        if t.display == 0 { GuideOverlay(guides: t.guides, size: size, aspect: t.frameAspect) }
                        if t.display == 0, t.exposure.ae == 1, let m = t.exposure.meter {
                            MeterBar(stops: Double(m) / 30).position(x: size.width / 2, y: size.height - 22).allowsHitTesting(false)
                        }
                        // Faces and eyes the camera found; the one it focuses on in white.
                        ForEach(Array((t.display < 2 ? t.faces : []).enumerated()), id: \.offset) { _, f in
                            Rectangle()
                                .strokeBorder(f.isSelected ? Color.white : Color.white.opacity(0.45), lineWidth: (f.isEye ? 1.5 : 2) / zoom)
                                .frame(width: f.width * size.width, height: f.height * size.height)
                                .position(x: (f.x + f.width / 2) * size.width, y: (f.y + f.height / 2) * size.height)
                                .allowsHitTesting(false)
                        }
                    }
                    .scaleEffect(zoom)
                    .offset(pan)
                    .contentShape(Rectangle())
                    .gesture(SpatialTapGesture(count: 2).onEnded { _ in withAnimation(.easeOut(duration: 0.2)) { reset() } }
                        .exclusively(before: SpatialTapGesture().onEnded { v in
                            if closeOverlays() { return }
                            // Back from the zoomed view to the picture's own coordinates.
                            let cx = size.width / 2, cy = size.height / 2
                            let x = (v.location.x - cx - pan.width) / zoom + cx
                            let y = (v.location.y - cy - pan.height) / zoom + cy
                            t.focus(atX: min(1, max(0, x / size.width)), y: min(1, max(0, y / size.height)))
                        }))
                    .simultaneousGesture(MagnificationGesture()
                        .onChanged { m in zoom = min(8, max(1, zoomBase * m)); pan = clamp(pan, size) }
                        .onEnded { _ in zoomBase = zoom; if zoom <= 1.01 { reset() } })
                    .simultaneousGesture(DragGesture(minimumDistance: 12)
                        .onChanged { d in
                            guard zoom > 1.01 else { return }
                            pan = clamp(CGSize(width: panBase.width + d.translation.width, height: panBase.height + d.translation.height), size)
                        }
                        .onEnded { _ in panBase = pan })
                    .clipped()
                }
                .aspectRatio(t.frameAspect, contentMode: .fit)
                .overlay(alignment: .topLeading) {
                    if zoom > 1.01 {
                        Text(String(format: "×%.1f", zoom)).font(.system(size: 12, weight: .bold).monospacedDigit())
                            .padding(.horizontal, 8).padding(.vertical, 4).background(.black.opacity(0.6), in: Capsule())
                            .padding(10).padding(.top, 44)
                    }
                }
            } else {
                ConnectCard(t: t)
            }
        }
    }

    private func reset() { zoom = 1; zoomBase = 1; pan = .zero; panBase = .zero }

    /// Keeps the enlarged picture covering the view.
    private func clamp(_ p: CGSize, _ size: CGSize) -> CGSize {
        let mx = size.width * (zoom - 1) / 2, my = size.height * (zoom - 1) / 2
        return CGSize(width: min(mx, max(-mx, p.width)), height: min(my, max(-my, p.height)))
    }

    private var afColor: Color {
        switch t.afState {
        case .locked: return Theme.ok
        case .failed: return Theme.bad
        case .working: return Theme.accent
        case nil: return .white.opacity(0.8)
        }
    }
}

/// Peaking, zebras, false color, mono and the histogram, and the camera's own
/// liveview magnification.
/// The filter button: a plain button (a Menu here lost taps while the picture
/// redrew) that opens the monitor panel.
private struct ToolsMenu: View {
    @ObservedObject var t: TetherTest
    var body: some View {
        Button { withAnimation(.easeOut(duration: 0.15)) { t.showMonitorSettings.toggle() } } label: {
            Image(systemName: "camera.filters")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(t.showMonitorSettings || t.tools.any || t.showHistogram || t.guides != LiveGuides() ? Theme.accent : .white)
                .frame(width: 44, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Monitoring, in the app's own look: square cells, the accent colour, a
/// switch per aid and its settings right under it.
private struct MonitorPanel: View {
    @ObservedObject var t: TetherTest
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("MONITOR").font(.system(size: 11, weight: .bold)).tracking(1.2).foregroundStyle(Theme.accent)
                Spacer()
                Button { withAnimation(.easeOut(duration: 0.15)) { t.showMonitorSettings = false } } label: {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .bold)).frame(width: 36, height: 30)
                }
                .buttonStyle(.plain).foregroundStyle(Theme.secondary)
            }
            .padding(.leading, 12)
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    group("FOCUS PEAKING") {
                        Switch(title: "Peaking", on: $t.tools.peaking)
                        HStack(spacing: 8) {
                            ForEach(LiveTools.PeakColor.allCases, id: \.self) { c in
                                let on = t.tools.peakColor == c
                                Button { t.tools.peakColor = c } label: {
                                    Rectangle().fill(Color(red: c.ci.red, green: c.ci.green, blue: c.ci.blue))
                                        .frame(width: 26, height: 26)
                                        .overlay(Rectangle().strokeBorder(on ? Color.white : Color.white.opacity(0.15), lineWidth: on ? 2 : 1))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        Chips(options: [false, true], value: $t.tools.peakHigh, label: { $0 ? "High" : "Low" })
                    }
                    group("ZEBRA") {
                        Switch(title: "Highlights", on: $t.tools.zebra)
                        Chips(options: [0.70, 0.80, 0.90, 0.95, 1.0], value: $t.tools.zebraLevel, label: { "\(Int(($0 * 100).rounded()))%" })
                        Caption("Stripes where the picture is brighter than \(Int((t.tools.zebraLevel * 100).rounded()))% of full white")
                        Switch(title: "Shadows", on: $t.tools.shadowZebra)
                        Chips(options: [0.02, 0.05, 0.10, 0.15], value: $t.tools.shadowLevel, label: { "\(Int(($0 * 100).rounded()))%" })
                        Caption("Stripes where the picture is darker than \(Int((t.tools.shadowLevel * 100).rounded()))% of full white")
                    }
                    group("EXPOSURE") {
                        Switch(title: "False color", on: $t.tools.falseColor)
                        Switch(title: "Histogram", on: $t.showHistogram)
                        Switch(title: "Monochrome", on: $t.tools.mono)
                    }
                    group("GUIDES") {
                        Chips(options: LiveGuides.Grid.allCases, value: $t.guides.grid, label: { $0.rawValue })
                        Chips(options: LiveGuides.Frame.allCases, value: $t.guides.frame, label: { $0.rawValue }, columns: 3)
                        Switch(title: "Centre mark", on: $t.guides.centre)
                    }
                    if t.demo {
                        Button { t.nextDemoPicture() } label: {
                            Label("Next demo picture", systemImage: "photo.on.rectangle").font(.system(size: 13, weight: .medium))
                                .frame(maxWidth: .infinity, minHeight: 34).background(Color.white.opacity(0.08))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(12)
            }
        }
        .frame(width: 280)
        .background(Panel.background)
        .overlay(Rectangle().strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
    }

    private func group<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 10, weight: .semibold)).tracking(1).foregroundStyle(Color.white.opacity(0.5))
            content()
        }
    }
}

/// A line of explanation under a setting.
private struct Caption: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 11)).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// A row with a square switch: the whole row is the target.
private struct Switch: View {
    let title: String
    @Binding var on: Bool
    var body: some View {
        Button { on.toggle() } label: {
            HStack {
                Text(title).font(.system(size: 14, weight: .medium)).foregroundStyle(.white)
                Spacer()
                ZStack(alignment: on ? .trailing : .leading) {
                    Rectangle().fill(on ? Theme.accent : Color.white.opacity(0.15)).frame(width: 40, height: 22)
                    Rectangle().fill(on ? Color.black : Color.white.opacity(0.7)).frame(width: 18, height: 18).padding(2)
                }
            }
            .frame(minHeight: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.12), value: on)
    }
}

/// Choices as joined square cells, the chosen one lit.
private struct Chips<T: Hashable>: View {
    let options: [T]
    @Binding var value: T
    let label: (T) -> String
    var columns = 0
    var body: some View {
        let cols = columns > 0 ? columns : options.count
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 1), count: cols), spacing: 1) {
            ForEach(options, id: \.self) { o in
                let on = o == value
                Button { value = o } label: {
                    Text(label(o)).font(.system(size: 12, weight: on ? .bold : .medium).monospacedDigit())
                        .frame(maxWidth: .infinity, minHeight: 30)
                        .foregroundStyle(on ? Color.black : Color.white.opacity(0.85))
                        .background(on ? Theme.accent : Color(white: 0.12))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .background(Color.white.opacity(0.12))
    }
}

/// Steps through the camera's LIVE ZOOM values (a real crop of the sensor).
private struct CameraZoomButton: View {
    @ObservedObject var t: TetherTest
    var body: some View {
        Button { t.stepLiveZoom() } label: {
            VStack(spacing: 1) {
                Image(systemName: "plus.magnifyingglass").font(.system(size: 21, weight: .medium))
                Text(t.liveZoom.map { XSDKValues.liveZoomLabel($0) } ?? "×1").font(.system(size: 12, weight: .semibold).monospacedDigit())
            }
            .foregroundStyle((t.liveZoom ?? 1) != (t.liveZooms.first ?? 1) ? Theme.accent : .white)
            .frame(width: 44, height: 40)
        }
        .buttonStyle(.plain)
        .disabled(t.liveZooms.count < 2)
        .opacity(t.liveZooms.count < 2 ? 0.4 : 1)
    }
}

/// Bottom left over the picture: luminance histogram, and the false color key.
private struct MonitorOverlay: View {
    @ObservedObject var t: TetherTest
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if t.tools.falseColor {
                HStack(spacing: 4) {
                    ForEach(FalseColor.bands, id: \.name) { b in
                        HStack(spacing: 3) {
                            Rectangle().fill(Color(red: b.color.0, green: b.color.1, blue: b.color.2)).frame(width: 9, height: 9)
                            Text(b.name).font(.system(size: 9, weight: .medium))
                        }
                    }
                }
                .padding(6).background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
            }
            if t.showHistogram { HistogramView(frame: t.liveFrame) }
        }
        .allowsHitTesting(false)
    }
}

private struct ConnectCard: View {
    @ObservedObject var t: TetherTest
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: t.link == .usb ? "cable.connector" : "personalhotspot")
                .font(.system(size: 30, weight: .light)).foregroundStyle(Theme.accent)
            Text(t.connecting ? (t.link == .hotspot ? "Now switch the camera off and on" : "Looking for the camera…") : "Connect the camera")
                .font(.system(size: 19, weight: .semibold))
            if t.connecting && t.link == .hotspot {
                Text("The phone keeps looking. The camera joins as it starts up on the hotspot (or when wireless tethering is started again).")
                    .font(.system(size: 12)).foregroundStyle(Theme.secondary)
                    .multilineTextAlignment(.center).frame(maxWidth: 360)
            }
            Picker("Link", selection: $t.link) {
                ForEach(TetherTest.Link.allCases, id: \.self) { Text($0 == .usb ? "USB cable" : "Personal Hotspot").tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 320)
            .disabled(t.connecting)
            Text(t.link == .usb
                 ? "Camera: CONNECTION MODE › USB TETHER SHOOTING AUTO, then plug it in."
                 : "Turn on Personal Hotspot, join the camera to it and start wireless tethering on the camera.")
                .font(.system(size: 12)).foregroundStyle(Theme.secondary)
                .multilineTextAlignment(.center).frame(maxWidth: 340)
            Button {
                t.connecting ? t.disconnect("Cancel") : t.connect()
            } label: {
                HStack(spacing: 8) {
                    if t.connecting { ProgressView().tint(.black) }
                    Text(t.connecting ? "Cancel" : "Connect").font(.system(size: 15, weight: .semibold))
                }
                .frame(width: 180, height: 42)
                .background(t.connecting ? Color.white.opacity(0.85) : Theme.accent, in: Capsule())
                .foregroundStyle(.black)
            }
            .buttonStyle(.plain)
            if !t.connecting {
                Button("Try without a camera") { t.startDemo() }
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.secondary)
            }
            if let p = t.problem, !t.connecting {
                VStack(alignment: .leading, spacing: 6) {
                    Label(p.title, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.accent)
                    ForEach(Array(p.steps.enumerated()), id: \.offset) { i, step in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("\(i + 1)").font(.system(size: 11, weight: .bold).monospacedDigit()).foregroundStyle(Theme.secondary)
                            Text(step).font(.system(size: 12)).foregroundStyle(.white.opacity(0.85)).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: 400, alignment: .leading)
                .background(Color.white.opacity(0.06))
                .overlay(Rectangle().strokeBorder(Theme.accent.opacity(0.35), lineWidth: 1))
            } else if t.connecting, let last = t.log.first {
                Text(last).font(.system(size: 11)).foregroundStyle(Theme.secondary)
                    .lineLimit(1).frame(maxWidth: 380)
            }
        }
        .padding(24)
    }
}

// MARK: - Sheets

private struct SettingsSheet: View {
    @ObservedObject var t: TetherTest
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section("Connection") {
                    LabeledContent("Camera", value: t.connected ? t.status : "Not connected")
                    Picker("Link", selection: $t.link) {
                        ForEach(TetherTest.Link.allCases, id: \.self) { Text($0 == .usb ? "USB cable" : "Personal Hotspot").tag($0) }
                    }
                    .disabled(t.connected || t.connecting)
                    if t.connected {
                        Button("Disconnect", role: .destructive) { t.disconnect(); dismiss() }
                    }
                }
                Section {
                    Picker("Preset", selection: $t.liveQuality) {
                        ForEach(TetherTest.LiveQuality.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Size", selection: $t.liveSize) {
                        ForEach([1, 2, 3], id: \.self) { Text(XSDKValues.liveSizeLabel($0)).tag($0) }
                    }
                    Picker("Quality", selection: $t.liveQ) {
                        ForEach([1, 2, 3], id: \.self) { Text(XSDKValues.liveQualityLabel($0)).tag($0) }
                    }
                    LabeledContent("Arriving", value: t.frameSize == .zero ? "—" : String(format: "%.0f × %.0f, %.0f fps", t.frameSize.width, t.frameSize.height, t.fps))
                } header: { Text("Liveview") } footer: {
                    Text("Larger and finer frames are sharper; smaller ones come faster, which matters over Wi-Fi. Kept separately for USB and Wi-Fi.")
                }
                Section {
                    Picker("Receive", selection: $t.receive) {
                        ForEach(TetherTest.Receive.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                } footer: {
                    Text("While a picture is being received the shutter waits; over Wi-Fi a RAF takes a while. JPEG / HEIF only skips the RAF, which stays on the card.")
                }
                Section {
                    Toggle("Reconnect after a drop", isOn: $t.autoConnect)
                }
                Section {
                    Toggle("Phone sets the camera", isOn: $t.phoneSets)
                    Toggle("Keep changes on the camera", isOn: $t.keepOnCamera)
                } footer: {
                    Text("Phone sets the camera: on, PC priority, the camera's own dials are frozen and every setting here is accepted; off, the camera's dials lead.\nKeep changes on the camera: off puts every setting changed from the phone back as it was when you disconnect.")
                }
                Section("Diagnostics") {
                    if t.link == .hotspot && !t.connected { Button("Listen test (60 s, no SDK)") { t.listenTest(); dismiss() } }
                    if t.connected { Button(t.watchingProps ? "Watching properties…" : "Watch properties (60 s)") { t.watchProperties(); dismiss() }.disabled(t.watchingProps) }
                    NavigationLink("Probe") { ProbeView().navigationTitle("Probe") }
                }
                Section {
                    ScrollView {
                        Text(t.log.joined(separator: "\n")).font(.system(size: 10, design: .monospaced))
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minHeight: 160, maxHeight: 280)
                } header: {
                    HStack { Text("Log"); Spacer(); Button("Copy") { UIPasteboard.general.string = t.logText }.font(.caption) }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .preferredColorScheme(.dark)
    }
}

private struct GallerySheet: View {
    @ObservedObject var t: TetherTest
    let openNewest: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var path: [UUID] = []

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 6)], spacing: 6) {
                    ForEach(t.shots) { s in
                        NavigationLink(value: s.id) {
                            VStack(alignment: .leading, spacing: 4) {
                                Group {
                                    if let th = s.thumb { Image(uiImage: th).resizable().scaledToFill() } else { Theme.panelHigh }
                                }
                                .frame(height: 104).frame(maxWidth: .infinity).clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                Text(s.name).font(.system(size: 11, weight: .medium)).lineLimit(1)
                                Text(s.label).font(.system(size: 10).monospacedDigit()).foregroundStyle(Theme.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(12)
            }
            .overlay { if t.shots.isEmpty { Text("Pictures taken while connected appear here.").foregroundStyle(Theme.secondary) } }
            .navigationTitle("\(t.shots.count) received")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
            .navigationDestination(for: UUID.self) { id in ShotPager(t: t, start: id) }
        }
        .preferredColorScheme(.dark)
        .onAppear { if openNewest, let first = t.shots.first { path = [first.id] } }
    }
}

/// Full screen, swipe between pictures, pinch to zoom, share from the bar.
private struct ShotPager: View {
    @ObservedObject var t: TetherTest
    let start: UUID
    @State private var current: UUID?
    var body: some View {
        let shot = t.shots.first { $0.id == (current ?? start) }
        TabView(selection: Binding(get: { current ?? start }, set: { current = $0 })) {
            ForEach(t.shots) { s in
                ZoomableShot(shot: s).tag(s.id)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .background(Color.black.ignoresSafeArea())
        .navigationTitle(shot?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(shot?.name ?? "").font(.system(size: 14, weight: .semibold))
                    Text(shot?.label ?? "").font(.system(size: 11).monospacedDigit()).foregroundStyle(Theme.secondary)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                if let url = shot?.url { ShareLink(item: url) { Image(systemName: "square.and.arrow.up") } }
            }
        }
    }
}

/// The JPEG or HEIF itself when that is what arrived; for a RAF, the preview
/// the camera sent with it.
private struct ZoomableShot: View {
    let shot: TetherTest.Shot
    @State private var image: UIImage?
    @State private var scale: CGFloat = 1
    @State private var base: CGFloat = 1
    var body: some View {
        Group {
            if let img = image ?? shot.thumb {
                Image(uiImage: img).resizable().scaledToFit()
                    .scaleEffect(scale)
                    .gesture(MagnificationGesture()
                        .onChanged { scale = max(1, min(6, base * $0)) }
                        .onEnded { _ in base = scale })
                    .onTapGesture(count: 2) { withAnimation { scale = scale > 1 ? 1 : 2.5; base = scale } }
            } else {
                Text("No preview").foregroundStyle(Theme.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: shot.id) {
            guard image == nil, let url = shot.url, ["JPG", "JPEG", "HEIC", "HEIF"].contains(url.pathExtension.uppercased()) else { return }
            let loaded = await Task.detached { UIImage(contentsOfFile: url.path)?.preparingForDisplay() }.value
            image = loaded
        }
    }
}

// MARK: - Orientation

/// The orientations the app allows right now, read by the app delegate.
@MainActor
enum Orientation {
    static var mask: UIInterfaceOrientationMask = .all
    static func lock(_ m: UIInterfaceOrientationMask) {
        mask = m
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: m == .landscape ? .landscapeRight : m)) { _ in }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated { Orientation.mask }
    }
}

// MARK: - Manual focus

/// The lens position as a slider, shown in MF: infinity at the top (or left),
/// nearest at the bottom (or right), the distance the camera's scale gives,
/// and single steps either way.
private struct FocusSlider: View {
    @ObservedObject var t: TetherTest
    let vertical: Bool
    @State private var dragging: Int?

    var body: some View {
        let span = t.focusSpan
        let pos = dragging ?? t.focusPos ?? (span.lowerBound + span.upperBound) / 2
        let fraction = Double(pos - span.lowerBound) / Double(max(1, span.upperBound - span.lowerBound))
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))
        layout {
            step(-6, "chevron.up", "chevron.left")
            Text("∞").font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.secondary)
            GeometryReader { g in
                let length = vertical ? g.size.height : g.size.width
                ZStack(alignment: vertical ? .top : .leading) {
                    Capsule().fill(Color.white.opacity(0.18))
                        .frame(width: vertical ? 4 : nil, height: vertical ? nil : 4)
                    Capsule().fill(Theme.accent)
                        .frame(width: vertical ? 4 : length * fraction, height: vertical ? length * fraction : 4)
                    Circle().fill(.white).frame(width: 22, height: 22).shadow(radius: 2)
                        // Centred on the track: the stack already centres it across.
                        .offset(x: vertical ? 0 : length * fraction - 11, y: vertical ? length * fraction - 11 : 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: vertical ? .top : .leading)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                    let along = vertical ? v.location.y : v.location.x
                    let f = min(1, max(0, along / max(1, length)))
                    let target = span.lowerBound + Int((Double(span.upperBound - span.lowerBound) * f).rounded())
                    // A detent every 1/40 of the travel, as a focus ring's feel.
                    if let was = dragging, was / max(1, (span.upperBound - span.lowerBound) / 40) != target / max(1, (span.upperBound - span.lowerBound) / 40) { Haptics.tick() }
                    dragging = target
                    t.setFocus(target)
                }.onEnded { _ in dragging = nil })
            }
            .frame(width: vertical ? 30 : nil, height: vertical ? nil : 30)
            Text("near").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.secondary)
            step(6, "chevron.down", "chevron.right")
            Text(t.focusScale.map { FujiFocusDistance.label($0) } ?? "\(pos)")
                .font(.system(size: 16, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(Theme.accent).fixedSize()
        }
        .padding(vertical ? 6 : 8)
    }

    private func step(_ d: Int, _ v: String, _ h: String) -> some View {
        Button { t.setFocus((t.focusPos ?? t.focusSpan.lowerBound) + d) } label: {
            Image(systemName: vertical ? v : h).font(.system(size: 14, weight: .bold)).frame(width: 32, height: 28)
        }
        .buttonStyle(.plain).foregroundStyle(.white)
    }
}


/// The bars over the picture: dark, see-through, blurred behind.
enum Bar {
    static var background: some View {
        // Mostly clear: a light blur keeps the text readable over a bright picture.
        ZStack { Rectangle().fill(.ultraThinMaterial).opacity(0.45); Color.black.opacity(0.18) }
    }
}


/// Landscape, under the setting tiles: the lens position across the margin,
/// infinity on the left; single steps and the distance below.
private struct RailFocus: View {
    @ObservedObject var t: TetherTest
    @State private var dragging: Int?
    var body: some View {
        let span = t.focusSpan
        let pos = dragging ?? t.focusPos ?? (span.lowerBound + span.upperBound) / 2
        let f = Double(pos - span.lowerBound) / Double(max(1, span.upperBound - span.lowerBound))
        VStack(spacing: 6) {
            HStack {
                Text("∞").font(.system(size: 15, weight: .semibold))
                Spacer()
                Text("FOCUS").font(.system(size: 10, weight: .semibold)).tracking(1)
                Spacer()
                Text("near").font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(Theme.secondary)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.18)).frame(height: 4)
                    Capsule().fill(Theme.accent).frame(width: g.size.width * f, height: 4)
                    Circle().fill(.white).frame(width: 22, height: 22).shadow(radius: 2)
                        .offset(x: g.size.width * f - 11)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                    let x = min(1, max(0, v.location.x / max(1, g.size.width)))
                    let target = span.lowerBound + Int((Double(span.upperBound - span.lowerBound) * x).rounded())
                    if let was = dragging, was / max(1, (span.upperBound - span.lowerBound) / 40) != target / max(1, (span.upperBound - span.lowerBound) / 40) { Haptics.tick() }
                    dragging = target
                    t.setFocus(target)
                }.onEnded { _ in dragging = nil })
            }
            .frame(height: 28)
            HStack {
                Button { t.setFocus(pos - 6) } label: { Image(systemName: "chevron.left").frame(width: 28, height: 30) }
                Spacer()
                Text(t.focusScale.map { FujiFocusDistance.label($0) } ?? "\(pos)")
                    .font(.system(size: 16, weight: .semibold, design: .rounded).monospacedDigit()).foregroundStyle(Theme.accent)
                    .lineLimit(1).fixedSize()
                Spacer()
                Button { t.setFocus(pos + 6) } label: { Image(systemName: "chevron.right").frame(width: 28, height: 30) }
            }
            .buttonStyle(.plain).foregroundStyle(.white).font(.system(size: 15, weight: .bold))
        }
        .padding(10)
        .background(Color(white: 0.09).opacity(0.82), ignoresSafeAreaEdges: [])
        .overlay(Rectangle().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
    }
}


/// Where the Dynamic Island is in landscape: on the left edge in landscape
/// right (the top of the phone turned left), on the right in landscape left.
enum Island {
    enum Side { case left, right, none }
    /// Room for the screen's rounded corners next to the edge.
    static let corner: CGFloat = 16
    @MainActor static func side() -> Side {
        switch UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first?.effectiveGeometry.interfaceOrientation {
        case .landscapeRight: return .left
        case .landscapeLeft: return .right
        default: return .none
        }
    }
}


/// The AF frame's size in grid cells by the camera's size field (SDK manual
/// p. 242): zone 17 to 20 = 3x3, 5x3, 5x5, 7x7; wide 0 = the whole 13x7 grid,
/// drawn as no frame; tracking 3 and single 1 to 6 sit in one cell, single
/// from smallest (1) to largest (6). The manual gives no ratio for the single
/// steps: 6 is taken as the whole cell and 1 to 5 in even steps below it.
enum AFFrame {
    static func cells(size: Int?) -> (w: Double, h: Double)? {
        switch size {
        case 0: return nil
        case 17: return (3, 3); case 18: return (5, 3); case 19: return (5, 5); case 20: return (7, 7)
        case let n? where (1...6).contains(n): let c = 0.5 + 0.1 * Double(n - 1); return (c, c)
        default: return (1, 1)
        }
    }
}


// MARK: - Guides and monitor settings

/// Grid, aspect-ratio frame guide and centre mark over the picture.
private struct GuideOverlay: View {
    let guides: LiveGuides
    let size: CGSize
    let aspect: Double
    var body: some View {
        ZStack {
            Path { p in
                let n: Int = guides.grid == .thirds ? 3 : guides.grid == .quarters ? 4 : 0
                if n > 0 {
                    for i in 1..<n {
                        let x = size.width * CGFloat(i) / CGFloat(n), y = size.height * CGFloat(i) / CGFloat(n)
                        p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: size.height))
                        p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: size.width, y: y))
                    }
                }
                if guides.grid == .cross || guides.centre {
                    let c = CGPoint(x: size.width / 2, y: size.height / 2), l: CGFloat = 14
                    p.move(to: CGPoint(x: c.x - l, y: c.y)); p.addLine(to: CGPoint(x: c.x + l, y: c.y))
                    p.move(to: CGPoint(x: c.x, y: c.y - l)); p.addLine(to: CGPoint(x: c.x, y: c.y + l))
                }
            }
            .stroke(Color.white.opacity(0.55), lineWidth: 1)
            if let r = guides.frame.ratio {
                // The area outside the chosen ratio, dimmed, with its edge drawn.
                let inner: CGSize = r >= aspect ? CGSize(width: size.width, height: size.width / r) : CGSize(width: size.height * r, height: size.height)
                let rect = CGRect(x: (size.width - inner.width) / 2, y: (size.height - inner.height) / 2, width: inner.width, height: inner.height)
                Path { p in p.addRect(CGRect(origin: .zero, size: size)); p.addRect(rect) }
                    .fill(Color.black.opacity(0.45), style: FillStyle(eoFill: true))
                Path { p in p.addRect(rect) }.stroke(Color.white.opacity(0.7), lineWidth: 1)
            }
        }
        .allowsHitTesting(false)
    }
}



/// The liveview picture alone: the only view that redraws per frame.
private struct LivePicture: View {
    @ObservedObject var frame: TetherTest.LiveFrame
    let sharp: Bool
    var body: some View {
        if let f = frame.image {
            Image(uiImage: f).resizable().interpolation(sharp ? .high : .medium)
        } else {
            Color.black.overlay(Text("Waiting for liveview…").font(.system(size: 13)).foregroundStyle(Theme.secondary))
        }
    }
}

private struct HistogramView: View {
    @ObservedObject var frame: TetherTest.LiveFrame
    var body: some View {
        let h = frame.histogram, n = LiveHistogram.bins
        if h.count == 4 * n + 2 {
            let low = h[4 * n], high = h[4 * n + 1]
            HStack(spacing: 0) {
                // A lamp at each end: lit when over half a percent of the frame is
                // crushed to black or blown to white.
                Rectangle().fill(low > 0.005 ? Theme.bad : Color.white.opacity(0.12)).frame(width: 3, height: 64)
                Canvas { ctx, size in
                    func curve(_ start: Int) -> Path {
                        var p = Path()
                        p.move(to: CGPoint(x: 0, y: size.height))
                        for i in 0..<n {
                            let x = size.width * CGFloat(i) / CGFloat(n - 1)
                            p.addLine(to: CGPoint(x: x, y: size.height * (1 - CGFloat(h[start + i]))))
                        }
                        p.addLine(to: CGPoint(x: size.width, y: size.height)); p.closeSubpath()
                        return p
                    }
                    // Quarter lines, as on a monitor's scope.
                    for q in 1..<4 {
                        let x = size.width * CGFloat(q) / 4
                        ctx.stroke(Path { $0.move(to: CGPoint(x: x, y: 0)); $0.addLine(to: CGPoint(x: x, y: size.height)) },
                                   with: .color(.white.opacity(0.1)), lineWidth: 1)
                    }
                    ctx.blendMode = .plusLighter
                    ctx.fill(curve(0), with: .color(Color(red: 0.9, green: 0.15, blue: 0.15).opacity(0.55)))
                    ctx.fill(curve(n), with: .color(Color(red: 0.15, green: 0.85, blue: 0.25).opacity(0.55)))
                    ctx.fill(curve(2 * n), with: .color(Color(red: 0.2, green: 0.4, blue: 1).opacity(0.6)))
                    ctx.blendMode = .normal
                    var line = Path()
                    for i in 0..<n {
                        let pt = CGPoint(x: size.width * CGFloat(i) / CGFloat(n - 1), y: size.height * (1 - CGFloat(h[3 * n + i])))
                        if i == 0 { line.move(to: pt) } else { line.addLine(to: pt) }
                    }
                    ctx.stroke(line, with: .color(.white.opacity(0.9)), lineWidth: 1.2)
                }
                .frame(width: 168, height: 64)
                Rectangle().fill(high > 0.005 ? Theme.bad : Color.white.opacity(0.12)).frame(width: 3, height: 64)
            }
            .padding(6)
            .fixedSize()
            .background(Panel.background)
            .overlay(Rectangle().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
        }
    }
}


/// Panels over the picture (value dials, the monitor panel): dark enough to
/// read over a bright picture, a little of it still showing through.
enum Panel {
    static var background: some View {
        ZStack { Rectangle().fill(.ultraThinMaterial); Color.black.opacity(0.72) }
    }
}


// MARK: - Choosing values (after GFX Photo OS: a few choices side by side, a line saying what the choice does)

/// Up to four values side by side, picked with one tap, with what the current one does.
private struct Segments: View {
    let options: [Int]
    let current: Int?
    let label: (Int) -> String
    let note: String?
    let pick: (Int) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(spacing: 1) {
                ForEach(options, id: \.self) { o in
                    let on = o == current
                    Button { pick(o) } label: {
                        Text(label(o)).font(.system(size: 17, weight: on ? .bold : .medium, design: .rounded))
                            .foregroundStyle(on ? .black : .white).lineLimit(1).minimumScaleFactor(0.5)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(on ? Theme.accent : Color.white.opacity(0.06))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(6)
            if let note { NoteLine(text: note) }
        }
        .background(Panel.background)
        .overlay(Rectangle().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
    }
}

private struct NoteLine: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 11)).foregroundStyle(Theme.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .top) { Rectangle().fill(Color.white.opacity(0.1)).frame(height: 1) }
    }
}

/// What a value does, in one line, for the settings where that is not obvious.
enum Describe {
    /// Only where a choice is closed for a reason the screen does not show:
    /// the rest of the values say what they are by themselves.
    static func text(_ id: String, _ v: Int) -> String? {
        switch id {
        case "file": return v / 100 == 1 ? "RAW only: size, ratio and JPEG or HEIF open once a JPEG or HEIF is kept too" : nil
        default: return nil
        }
    }
}

/// Short taps under the finger: a value step, and the shutter.
enum Haptics {
    static func tick() { UISelectionFeedbackGenerator().selectionChanged() }
    static func shutter() { UIImpactFeedbackGenerator(style: .rigid).impactOccurred() }
}


/// In M: where the exposure sits against the camera's meter, -3 to +3 EV in
/// thirds, as the scale under a camera's viewfinder. The value is the raw
/// GetPhotometryLevel reading in the EV dial's units (tenths of a third).
private struct MeterBar: View {
    let stops: Double
    var body: some View {
        let clamped = min(3.2, max(-3.2, stops)), w: CGFloat = 220
        ZStack {
            HStack(spacing: 0) {
                ForEach(-9...9, id: \.self) { i in
                    Rectangle().fill(Color.white.opacity(i % 3 == 0 ? 0.9 : 0.45))
                        .frame(width: 1, height: i == 0 ? 10 : i % 3 == 0 ? 7 : 4)
                    if i < 9 { Spacer(minLength: 0) }
                }
            }
            .frame(width: w, height: 10, alignment: .bottom)
            Triangle().fill(abs(stops) > 3 ? Theme.bad : Theme.accent).frame(width: 9, height: 7)
                .offset(x: CGFloat(clamped / 3) * w / 2, y: -9)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
    }
}

private struct Triangle: Shape {
    func path(in r: CGRect) -> Path {
        Path { p in p.move(to: CGPoint(x: r.minX, y: r.minY)); p.addLine(to: CGPoint(x: r.maxX, y: r.minY)); p.addLine(to: CGPoint(x: r.midX, y: r.maxY)); p.closeSubpath() }
    }
}

/// The colour temperature on a warm-to-cool strip, 2500 to 10000 K.
private struct KelvinBar: View {
    let kelvin: Int?
    var estimated = false
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            GeometryReader { g in
                let f = kelvin.map { CGFloat((min(10000, max(2500, $0)) - 2500)) / 7500 }
                ZStack(alignment: .leading) {
                    LinearGradient(colors: [Color(red: 1, green: 0.55, blue: 0.2), Color(red: 1, green: 0.95, blue: 0.85), Color(red: 0.55, green: 0.7, blue: 1)],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(height: 6).clipShape(Capsule())
                    if let f { Rectangle().fill(.white).frame(width: 2, height: 14).offset(x: f * (g.size.width - 2)) }
                }
                .frame(maxHeight: .infinity)
            }
            .frame(height: 14)
            HStack {
                Text("2500").font(.system(size: 9)).foregroundStyle(Theme.secondary)
                Spacer()
                Text(kelvin.map { (estimated ? "≈" : "") + "\($0) K" } ?? "—").font(.system(size: 12, weight: .semibold).monospacedDigit())
                Spacer()
                Text("10000").font(.system(size: 9)).foregroundStyle(Theme.secondary)
            }
        }
        .padding(10)
    }
}
