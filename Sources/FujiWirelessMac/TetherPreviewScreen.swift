import AppKit
import CoreImage.CIFilterBuiltins
import FujiPTP
import FujiXSDK
import SwiftUI

// Liveview and its marks: faces, the AF frame, the focus pill, the star meter.

struct TetherPreview: View {
    @ObservedObject var tether: TetherSession
    let histogramOnPicture: Bool
    @State private var blackout = 0.0

    private var afColor: Color {
        switch tether.afState {
        case .locked: return TetherTheme.good
        case .failed: return TetherTheme.bad
        default: return TetherTheme.accent
        }
    }

    var body: some View {
        GeometryReader { geo in
            let rect = tetherFit(tether.frameSize, in: geo.size)
            ZStack(alignment: .topLeading) {
                if tether.frameSize != nil {
                    // The loupe without camera zoom: the middle quarter, where stars are measured.
                    TetherLiveImage(live: tether.live, middleOnly: tether.loupe && !tether.cameraZoomed)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                } else {
                    VStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Starting liveview").font(.system(size: 12)).foregroundStyle(TetherTheme.text3)
                    }
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
                }
                if tether.frameSize != nil {
                    Group {
                        if let ghost = tether.overlayImage {
                            Image(nsImage: ghost).resizable().opacity(tether.ghostOpacity)
                        }
                        if let ratio = tether.cropMask.ratio { TetherCropOverlay(ratio: ratio, label: tether.cropMask.label) }
                        if tether.overlays.contains(.grid) { TetherGridOverlay(style: tether.grid, color: tether.gridColor) }
                        if tether.overlays.contains(.center) { CenterMarkerOverlay() }
                    }
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
                    .allowsHitTesting(false)
                }
                if let box = tether.afBox, !tether.loupe {
                    let turn = FujiTurn(tether.liveTurns)
                    let cell = FujiAFGrid.point(h: box.h, v: box.v, aspect: turn.sensorAspect(display: tether.frameAspect))
                    let at = turn.toDisplay(x: cell.x, y: cell.y)
                    AFMark(x: at.x, y: at.y, color: afColor, imageRect: rect)
                }
                ForEach(Array((tether.loupe ? [] : tether.faces).enumerated()), id: \.offset) { _, face in
                    FaceMark(face: face, imageRect: rect, turn: FujiTurn(tether.liveTurns))
                }
                if tether.loupe, tether.frameSize != nil {
                    TetherStarMeter(tether: tether)
                        .position(x: rect.minX + 131, y: rect.minY + 66)
                }
                if let spot = tether.spotReading, tether.frameSize != nil, !tether.loupe {
                    TetherSpotMark(stops: spot.stops)
                        .position(x: rect.minX + spot.x * rect.width, y: rect.minY + spot.y * rect.height + 12)
                        .allowsHitTesting(false)
                }
                if tether.overlays.contains(.meter), tether.frameSize != nil {
                    TetherMeterReadout(pulse: tether.pulse)
                        .frame(height: min(260, rect.height * 0.55))
                        .position(x: rect.minX + 34, y: rect.midY)
                        .allowsHitTesting(false)
                }
                if tether.overlays.contains(.falseColor), tether.frameSize != nil {
                    TetherFalseColorLegend()
                        .position(x: rect.midX, y: rect.minY + 22)
                        .allowsHitTesting(false)
                }
                if histogramOnPicture, tether.overlays.contains(.histogram), tether.frameSize != nil {
                    TetherPulseHistogram(pulse: tether.pulse, onPicture: true)
                        .frame(width: 180, height: 90)
                        .position(x: rect.maxX - 100, y: rect.maxY - 55)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { point in
                guard rect.width > 0, rect.height > 0, rect.contains(point) else { return }
                let x = (point.x - rect.minX) / rect.width, y = (point.y - rect.minY) / rect.height
                // Option-click reads the light there; a plain click focuses.
                // Control-click makes that spot neutral on the screen.
                let keys = NSEvent.modifierFlags
                if keys.contains(.control) { tether.pickLiveWB(x: x, y: y) }
                else if keys.contains(.option) { tether.meterSpot(x: x, y: y) }
                else { tether.spotReading = nil; tether.focus(atX: x, y: y) }
            }
            .overlay(alignment: .bottom) { transferPill }
            .overlay(alignment: .bottom) {
                if tether.run != nil || tether.bulbEnds != nil || tether.making != nil {
                    if tether.transfer == nil { TetherRunPill(tether: tether).padding(.bottom, 26) }
                } else if tether.frameSize != nil, tether.transfer == nil {
                    TetherFocusPill(tether: tether).padding(.bottom, 26)
                }
            }
            .background(TetherFocusWheel(isActive: tether.frameSize != nil && tether.reviewShotID == nil) { tether.nudgeFocus(steps: $0) })
            .overlay { reconnectLayer }
            .overlay {
                // The camera's blackout: the shot is felt before it arrives.
                Color.black.opacity(blackout)
                    .frame(width: rect.width, height: rect.height)
                    .allowsHitTesting(false)
            }
            .overlay {
                if let id = tether.reviewShotID, let shot = tether.shots.first(where: { $0.id == id }) {
                    TetherReview(tether: tether, shot: shot)
                        .id(shot.id)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.14), value: tether.reviewShotID)
        }
        .background(TetherTheme.canvas)
        .onChange(of: tether.isShooting) { shooting in
            guard shooting else { return }
            blackout = 0.92
            withAnimation(.easeOut(duration: 0.22)) { blackout = 0 }
        }
    }

    /// A full-file read holds the SDK, so the picture really does stop.
    @ViewBuilder private var transferPill: some View {
        if let transfer = tether.transfer {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(transfer.label).font(.system(size: 12, weight: .medium)).foregroundStyle(TetherTheme.text)
                Text("Liveview resumes after transfer").font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
                Text(transfer.started, style: .timer).font(.system(size: 12)).monospacedDigit().foregroundStyle(TetherTheme.text2)
            }
            .padding(.horizontal, 14).frame(height: 34)
            .background(Capsule().fill(TetherTheme.panel.opacity(0.94)))
            .overlay(Capsule().stroke(TetherTheme.line))
            .padding(.bottom, 26)
        }
    }

    @ViewBuilder private var reconnectLayer: some View {
        if let attempt = tether.reconnectAttempt {
            ZStack {
                Color.black.opacity(0.55)
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Reconnecting").font(.system(size: 15, weight: .semibold)).foregroundStyle(TetherTheme.text)
                    Text("Attempt \(attempt). " + (tether.isUSB ? "Check that the camera is on and the cable is in." : "Check that the camera is on and the hotspot is up."))
                        .font(.system(size: 12)).foregroundStyle(TetherTheme.text2)
                    Button("Stop") { tether.cancelSearch() }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(TetherTheme.accent)
                        .padding(.top, 4)
                }
                .padding(.horizontal, 26).padding(.vertical, 20)
                .background(RoundedRectangle(cornerRadius: 12).fill(TetherTheme.panel))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(TetherTheme.line))
            }
        }
    }
}

/// A face or eye the camera found; the one it is focusing on is brighter.
struct FaceMark: View {
    let face: XSDKCamera.Face
    let imageRect: CGRect
    var turn = FujiTurn(0)

    var body: some View {
        // The camera gives the frame on the sensor's picture; the liveview may be turned.
        let centre = turn.toDisplay(x: face.x + face.width / 2, y: face.y + face.height / 2)
        let w = turn.isSideways ? face.height : face.width, h = turn.isSideways ? face.width : face.height
        RoundedRectangle(cornerRadius: 3)
            .stroke(face.isSelected ? TetherTheme.good : Color.white.opacity(0.65), lineWidth: 1.5)
            .frame(width: imageRect.width * w, height: imageRect.height * h)
            .position(x: imageRect.minX + imageRect.width * centre.x,
                      y: imageRect.minY + imageRect.height * centre.y)
            .allowsHitTesting(false)
    }
}

/// Manual focus, in place of the lens ring: arrows for coarse and fine, a
/// meter for where the lens sits between near and infinity.
struct TetherFocusPill: View {
    @ObservedObject var tether: TetherSession
    @State private var dragging: Double?

    var body: some View {
        HStack(spacing: 2) {
            TetherHoldButton(symbol: "chevron.left.2", help: "Nearer, ten steps (⇧[); hold to drive fast",
                             tap: { tether.nudgeFocus(steps: 10) }, hold: { tether.startFocusDrive(nearer: true, fast: true) },
                             release: { tether.stopFocusDrive() })
            TetherHoldButton(symbol: "chevron.left", help: "Nearer, smallest step ([); hold to drive slowly",
                             tap: { tether.nudgeFocus(steps: 1) }, hold: { tether.startFocusDrive(nearer: true, fast: false) },
                             release: { tether.stopFocusDrive() })
            Text("MOD").font(.system(size: 9, weight: .semibold)).foregroundStyle(TetherTheme.text3)
            GeometryReader { geo in
                let w = geo.size.width
                ZStack(alignment: .leading) {
                    Capsule().fill(TetherTheme.control).frame(height: 3)
                    if let scale = tether.focusScale {
                        // What is sharp, then where focus sits.
                        Capsule().fill(TetherTheme.accent.opacity(0.4))
                            .frame(width: max(4, (scale.far - scale.near) * w), height: 7)
                            .offset(x: scale.near * w)
                    }
                    if let saved = tether.starScale {
                        Rectangle().fill(TetherTheme.text2).frame(width: 1.5, height: 11)
                            .offset(x: saved * (w - 2))
                            .help("Saved star focus")
                    }
                    if let at = dragging ?? tether.focusScale?.current {
                        Circle().fill(TetherTheme.accent).frame(width: 11, height: 11)
                            .offset(x: at * (w - 11))
                    }
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                // Drag anywhere along the scale: the lens goes there.
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let at = min(1, max(0, value.location.x / max(1, w)))
                        dragging = at
                        tether.setFocus(scale: at)
                    }
                    .onEnded { _ in dragging = nil })
            }
            .frame(width: 200)
            .padding(.horizontal, 4)
            Text("∞").font(.system(size: 12, weight: .semibold)).foregroundStyle(TetherTheme.text3)
            TetherHoldButton(symbol: "chevron.right", help: "Farther, smallest step (]); hold to drive slowly",
                             tap: { tether.nudgeFocus(steps: -1) }, hold: { tether.startFocusDrive(nearer: false, fast: false) },
                             release: { tether.stopFocusDrive() })
            TetherHoldButton(symbol: "chevron.right.2", help: "Farther, ten steps (⇧]); hold to drive fast",
                             tap: { tether.nudgeFocus(steps: -10) }, hold: { tether.startFocusDrive(nearer: false, fast: true) },
                             release: { tether.stopFocusDrive() })
            Rectangle().fill(TetherTheme.line).frame(width: 1, height: 18).padding(.horizontal, 4)
            IconButton(symbol: "plus.magnifyingglass", isOn: tether.loupe, help: "Magnify the middle and measure stars") { tether.toggleLoupe() }
            Menu {
                Button("Save Star Focus") { tether.saveStarFocus() }
                Button("Go to Star Focus") { tether.goToStarFocus() }.disabled(tether.starFocus == nil)
                Divider()
                Button("Find Star Focus") { tether.findStarFocus() }
                Divider()
                Button("AF Range: Near End Here") { tether.setLimiterEnd(nearEnd: true) }
                Button("AF Range: Far End Here") { tether.setLimiterEnd(nearEnd: false) }
            } label: {
                Image(systemName: "star").font(.system(size: 13))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .tint(tether.starFocus != nil ? TetherTheme.accent : TetherTheme.text2)
            .fixedSize()
            .frame(width: 30, height: 28)
            .help("Star focus")
        }
        .padding(.horizontal, 6).frame(height: 36)
        .background(Capsule().fill(TetherTheme.panel.opacity(0.94)))
        .overlay(Capsule().stroke(TetherTheme.line))
    }
}

/// Star size in the magnified patch, its recent history, and the scan.
struct TetherStarMeter: View {
    @ObservedObject var tether: TetherSession

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(tether.star.map { String(format: "%.1f", $0.hfd) } ?? tether.sharpness.map { String(format: "%.0f", $0) } ?? "–")
                    .font(.system(size: 22, weight: .semibold, design: .rounded)).monospacedDigit()
                    .foregroundStyle(TetherTheme.text)
                Text(tether.star != nil ? "px star size" : "sharpness").font(.system(size: 11)).foregroundStyle(TetherTheme.text2)
                Spacer(minLength: 0)
                if let n = tether.star?.stars {
                    Text("\(n) star\(n == 1 ? "" : "s")").font(.system(size: 11)).foregroundStyle(TetherTheme.text3)
                }
            }
            Canvas { ctx, size in
                let values = tether.star != nil ? tether.starHistory : tether.sharpHistory
                guard values.count > 1, let top = values.max(), let low = values.min() else { return }
                let span = max(0.5, top - low)
                var path = Path()
                for (i, v) in values.enumerated() {
                    let p = CGPoint(x: size.width * Double(i) / Double(values.count - 1),
                                    y: size.height * (1 - (top - v) / span) * 0.9 + 2)
                    if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
                }
                ctx.stroke(path, with: .color(TetherTheme.accent), lineWidth: 1.5)
            }
            .frame(height: 34)
            HStack {
                if let text = tether.scanning {
                    ProgressView().controlSize(.mini)
                    Text(text).font(.system(size: 11)).foregroundStyle(TetherTheme.text2)
                    Spacer()
                    Button("Stop") { tether.stopStarFocus() }.buttonStyle(.plain)
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(TetherTheme.accent)
                } else {
                    Button("Find Star Focus") { tether.findStarFocus() }.buttonStyle(.plain)
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(TetherTheme.accent)
                    Spacer()
                    Text(tether.star != nil ? "lower is sharper" : "higher is sharper").font(.system(size: 10)).foregroundStyle(TetherTheme.text3)
                }
            }
        }
        .padding(12)
        .frame(width: 230)
        .background(RoundedRectangle(cornerRadius: 10).fill(TetherTheme.panel.opacity(0.92)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(TetherTheme.line))
    }
}

/// Focus point as four corner brackets, kept inside the picture.
struct AFMark: View {
    let x: Double
    let y: Double
    let color: Color
    let imageRect: CGRect

    var body: some View {
        let side = max(44, imageRect.height * 0.13)
        let cx = min(max(imageRect.minX + imageRect.width * x, imageRect.minX + side / 2), imageRect.maxX - side / 2)
        let cy = min(max(imageRect.minY + imageRect.height * y, imageRect.minY + side / 2), imageRect.maxY - side / 2)
        Path { p in
            let a = side * 0.24
            for (sx, sy) in [(-1.0, -1.0), (1.0, -1.0), (1.0, 1.0), (-1.0, 1.0)] {
                let cornerX = sx * side / 2, cornerY = sy * side / 2
                p.move(to: CGPoint(x: cornerX - sx * a, y: cornerY))
                p.addLine(to: CGPoint(x: cornerX, y: cornerY))
                p.addLine(to: CGPoint(x: cornerX, y: cornerY - sy * a))
            }
        }
        .offset(x: cx, y: cy)
        .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        .shadow(color: .black.opacity(0.5), radius: 2)
        .allowsHitTesting(false)
    }
}

/// Large look at a shot. A click goes to full pixels at that spot; with a
/// shot held for comparing, both sides move together.

/// Redraws with the pulse, not with the session: four times a second.
struct TetherMeterReadout: View {
    @ObservedObject var pulse: TetherPulse
    var body: some View {
        if let stops = pulse.meter { TetherMeterTape(stops: stops, peak: pulse.meterPeak) }
    }
}
