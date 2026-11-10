import AppKit
import CoreImage.CIFilterBuiltins
import FujiPTP
import FujiXSDK
import SwiftUI

// Looking at shots: review, the filmstrip and the exposure dials.

struct TetherReview: View {
    @ObservedObject var tether: TetherSession
    let shot: TetherShot
    /// Where full-pixel view is centred, as a fraction of the picture.
    @State private var zoom: CGPoint?
    @State private var summary: String?

    private var held: TetherShot? {
        guard let id = tether.compareShotID, id != shot.id else { return nil }
        return tether.shots.first { $0.id == id }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            TetherTheme.canvas
            HStack(spacing: 2) {
                if let held {
                    TetherReviewPane(tether: tether, shot: held, zoom: $zoom)
                }
                TetherReviewPane(tether: tether, shot: shot, zoom: $zoom)
            }
            bar
        }
        .task(id: shot.files.count) {
            guard let file = shot.files.first else { return }
            summary = await Task.detached { TetherImages.summary(file) }.value
        }
    }

    private var bar: some View {
        HStack(spacing: 2) {
            IconButton(symbol: "chevron.left", help: "Newer (←)") { tether.reviewStep(-1) }
            if shot.isStillArriving {
                ProgressView().controlSize(.small).padding(.horizontal, 6)
                Text(tether.saveTarget == .card ? "Preview" : "Full file arriving")
                    .font(.system(size: 11)).foregroundStyle(TetherTheme.text2).padding(.trailing, 6)
            }
            if let file = shot.files.first {
                Text(file.deletingPathExtension().lastPathComponent)
                    .font(.system(size: 11, weight: .medium)).monospacedDigit()
                    .foregroundStyle(TetherTheme.text2).padding(.leading, 6)
            }
            if let summary {
                Text(summary).font(.system(size: 11)).monospacedDigit()
                    .foregroundStyle(TetherTheme.text3).padding(.horizontal, 8)
            }
            HStack(spacing: 0) {
                ForEach(1...5, id: \.self) { n in
                    Button { tether.keepReviewOpen(); tether.rate(shot.id, n) } label: {
                        Image(systemName: shot.rating >= n ? "star.fill" : "star")
                            .font(.system(size: 11))
                            .foregroundStyle(shot.rating >= n ? TetherTheme.accent : TetherTheme.text3)
                            .frame(width: 20, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("\(n) star\(n == 1 ? "" : "s") (\(n))")
                }
            }
            IconButton(symbol: "xmark.circle", isOn: shot.rating == -1, help: "Reject (X)") {
                tether.keepReviewOpen()
                tether.rate(shot.id, -1)
            }
            Rectangle().fill(TetherTheme.line).frame(width: 1, height: 18).padding(.horizontal, 4)
            IconButton(symbol: "rectangle.split.2x1", isOn: tether.compareShotID != nil, help: "Hold this shot to compare (C)") {
                tether.keepReviewOpen()
                tether.compareShotID = tether.compareShotID == nil ? shot.id : nil
            }
            IconButton(symbol: "square.2.layers.3d", isOn: tether.ghostShotID == shot.id, help: "Lay over the liveview") {
                tether.ghostShotID = tether.ghostShotID == shot.id ? nil : shot.id
                if tether.ghostShotID != nil { tether.reviewShotID = nil }
            }
            if let file = shot.files.first {
                IconButton(symbol: "folder", help: "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                IconButton(symbol: "trash", help: "Move to Trash (⌘⌫)") { tether.trash(shot.id) }
            }
            IconButton(symbol: "chevron.right", help: "Older (→)") { tether.reviewStep(1) }
            IconButton(symbol: "xmark", help: "Back to liveview (Esc)") {
                tether.reviewShotID = nil
                tether.compareShotID = nil
            }
        }
        .padding(3)
        .background(Capsule().fill(TetherTheme.panel.opacity(0.94)))
        .overlay(Capsule().stroke(TetherTheme.line))
        .padding(.bottom, 26)
    }
}

struct TetherReviewPane: View {
    @ObservedObject var tether: TetherSession
    let shot: TetherShot
    @Binding var zoom: CGPoint?
    @State private var full: NSImage?
    @State private var clipped: NSImage?
    @State private var dragBase: CGPoint?

    private var image: NSImage? { full ?? shot.preview }
    private var showClipping: Bool { tether.overlays.contains(.zebra) || falseColor }
    private var falseColor: Bool { tether.overlays.contains(.falseColor) }

    private var pixels: CGSize? {
        guard let rep = image?.representations.first, rep.pixelsWide > 0 else { return image?.size }
        return CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
    }

    var body: some View {
        GeometryReader { geo in
            let rect = tetherFit(pixels, in: geo.size)
            ZStack {
                if let image, let pixels {
                    if let zoom {
                        let c = centred(zoom, pixels, geo.size)
                        Image(nsImage: image).resizable()
                            .frame(width: pixels.width, height: pixels.height)
                            .position(x: geo.size.width / 2 + (0.5 - c.x) * pixels.width,
                                      y: geo.size.height / 2 + (0.5 - c.y) * pixels.height)
                    } else {
                        Image(nsImage: clipped ?? image).resizable()
                            .frame(width: rect.width, height: rect.height)
                            .position(x: rect.midX, y: rect.midY)
                        if shot.rating == -1 { Color.black.opacity(0.45).frame(width: rect.width, height: rect.height).position(x: rect.midX, y: rect.midY) }
                    }
                } else {
                    Text("No preview for this shot").font(.system(size: 13)).foregroundStyle(TetherTheme.text3)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 4).onChanged { value in
                guard let z = zoom, let pixels else { return }
                let base = dragBase ?? z
                dragBase = base
                zoom = centred(CGPoint(x: base.x - value.translation.width / pixels.width,
                                       y: base.y - value.translation.height / pixels.height), pixels, geo.size)
            }.onEnded { _ in dragBase = nil })
            .onTapGesture { point in
                tether.keepReviewOpen()
                if zoom != nil {
                    zoom = nil
                } else if rect.width > 0, rect.contains(point) {
                    zoom = CGPoint(x: (point.x - rect.minX) / rect.width, y: (point.y - rect.minY) / rect.height)
                }
            }
        }
        .task(id: shot.files.count) {
            let files = shot.files
            guard !files.isEmpty else { return }
            full = await Task.detached { TetherImages.quickest(files) }.value
            if let sharper = await Task.detached(operation: { TetherImages.sharpest(files) }).value { full = sharper }
        }
        .task(id: "\(showClipping)\(falseColor)\(shot.files.count)") {
            guard showClipping else { clipped = nil; return }
            let files = shot.files, preview = shot.preview, falseColor = falseColor
            clipped = await Task.detached { () -> NSImage? in
                guard let base = files.first.flatMap({ TetherImages.thumbnail($0, side: 2400) }) ?? preview else { return nil }
                guard let cg = base.cgImage(forProposedRect: nil, context: nil, hints: nil),
                      let out = ProcessedLiveview.applyEffects(cg, zebra: !falseColor, peaking: false, falseColor: falseColor) else { return nil }
                return NSImage(cgImage: out, size: base.size)
            }.value
        }
    }

    /// Stops the picture's edge at the pane's edge.
    private func centred(_ point: CGPoint, _ pixels: CGSize, _ pane: CGSize) -> CGPoint {
        func clamp(_ v: CGFloat, _ whole: CGFloat, _ view: CGFloat) -> CGFloat {
            let half = min(0.5, view / whole / 2)
            return min(1 - half, max(half, v))
        }
        return CGPoint(x: clamp(point.x, pixels.width, pane.width), y: clamp(point.y, pixels.height, pane.height))
    }
}

struct TetherFilmstrip: View {
    @ObservedObject var tether: TetherSession

    /// Always the same height, so the picture does not jump on the first shot.
    var body: some View {
        Group {
            if tether.shots.isEmpty {
                Text("Your shots will appear here")
                    .font(.system(size: 12)).foregroundStyle(TetherTheme.text3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(tether.shots) { shot in
                            Button { tether.review(shot.id) } label: { thumb(shot) }
                                .buttonStyle(.plain)
                                .contextMenu { menu(shot) }
                                .onDrag { shot.files.last.flatMap { NSItemProvider(contentsOf: $0) } ?? NSItemProvider() }
                                .transition(.scale(scale: 0.85).combined(with: .opacity))
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .animation(.easeOut(duration: 0.2), value: tether.shots.map(\.id))
                }
            }
        }
        .frame(height: 76)
        .background(TetherTheme.canvas)
        .overlay(alignment: .top) { Rectangle().fill(TetherTheme.line).frame(height: 1) }
    }

    @ViewBuilder private func menu(_ shot: TetherShot) -> some View {
        if let file = shot.files.first {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(shot.files) }
            Button("Open") { NSWorkspace.shared.open(file) }
            Divider()
        }
        Button(tether.ghostShotID == shot.id ? "Remove Overlay" : "Lay Over Liveview") {
            tether.ghostShotID = tether.ghostShotID == shot.id ? nil : shot.id
        }
        if !shot.files.isEmpty {
            Button("Move to Trash") { tether.trash(shot.id) }
        }
    }

    private func badge(_ shot: TetherShot) -> String? {
        let kinds = shot.files.map { $0.pathExtension.uppercased() }
        return kinds.isEmpty ? nil : kinds.sorted().reversed().joined(separator: "+")
    }

    private func thumb(_ shot: TetherShot) -> some View {
        let picked = tether.reviewShotID == shot.id
        return ZStack {
            RoundedRectangle(cornerRadius: 3).fill(TetherTheme.raised)
            if let p = shot.preview {
                Image(nsImage: p).resizable().aspectRatio(contentMode: .fill)
                    .frame(width: 90, height: 60)
                    .opacity(shot.isStillArriving ? 0.5 : 1)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            } else {
                Text(shot.files.first?.pathExtension ?? "")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(TetherTheme.text3)
            }
            if shot.isStillArriving { ProgressView().controlSize(.small) }
            if shot.failed {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(TetherTheme.accent)
            }
            if let badge = badge(shot) {
                Text(badge)
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(TetherTheme.text)
                    .padding(.horizontal, 3).padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 2).fill(Color.black.opacity(0.6)))
                    .padding(3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
            if shot.rating > 0 {
                HStack(spacing: 1) {
                    Image(systemName: "star.fill").font(.system(size: 7))
                    Text("\(shot.rating)").font(.system(size: 8, weight: .semibold))
                }
                .foregroundStyle(TetherTheme.accent)
                .padding(.horizontal, 3).padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 2).fill(Color.black.opacity(0.6)))
                .padding(3)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            } else if shot.rating == -1 {
                Color.black.opacity(0.5).clipShape(RoundedRectangle(cornerRadius: 3))
                Image(systemName: "xmark").font(.system(size: 13, weight: .semibold)).foregroundStyle(TetherTheme.text2)
            }
        }
        .frame(width: 90, height: 60)
        .overlay(RoundedRectangle(cornerRadius: 3).stroke(picked ? TetherTheme.accent : .clear, lineWidth: 2))
    }
}

/// An exposure value in the manner of a viewfinder readout. Scroll over it,
/// click it for the full list, or select it and use the up and down keys.
struct TetherDial: View {
    let control: XSDKControl
    let state: TetherSession.ControlState?
    let pending: Int?
    let isSelected: Bool
    let isBlocked: Bool
    let select: () -> Void
    let step: (Int) -> Void
    let pick: (Int) -> Void
    @State private var scrolled = 0.0
    @State private var hovering = false
    @State private var showList = false

    private var options: [Int] { state?.options ?? [] }
    private var canChange: Bool { options.count > 1 && !isBlocked }
    private var shown: Int? { pending ?? state?.value }
    private var isEV: Bool { control.id == "ev" }

    var body: some View {
        Button {
            select()
            if canChange { showList.toggle() }
        } label: { face }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .background(ScrollListener { delta in
                scrolled += delta
                if abs(scrolled) >= 12 {
                    step(scrolled > 0 ? 1 : -1)
                    scrolled = 0
                }
            })
            .popover(isPresented: $showList, arrowEdge: .top) { list }
            .help(help)
    }

    private var help: String {
        if state?.value == nil { return "Not available from this camera" }
        return options.count < 2 ? "Set on the camera" : "Scroll to change, or click for the list"
    }

    private var face: some View {
        VStack(spacing: 3) {
            TetherTheme.caption(control.title)
            Text(shown.map(control.label) ?? "–")
                .font(.system(size: 22, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(valueColor)
                .lineLimit(1).minimumScaleFactor(0.6)
            if isEV { meter } else { underline }
        }
        .frame(width: 104, height: 66)
        .background(RoundedRectangle(cornerRadius: 8).fill(hovering && canChange ? TetherTheme.raised : .clear))
        .contentShape(Rectangle())
    }

    private var valueColor: Color {
        if pending != nil { return TetherTheme.text2 }
        if state?.value == nil || options.count < 2 { return TetherTheme.text3 }
        return TetherTheme.text
    }

    private var underline: some View {
        Capsule().fill(isSelected ? TetherTheme.accent : .clear).frame(width: 34, height: 2).frame(height: 7)
    }

    /// Where the value sits on the camera's own compensation range.
    private var meter: some View {
        let index = shown.flatMap { options.firstIndex(of: $0) }
        let fraction = index.map { options.count > 1 ? Double($0) / Double(options.count - 1) : 0.5 } ?? 0.5
        return Canvas { ctx, size in
            let ticks = 7
            for i in 0..<ticks {
                let x = size.width * Double(i) / Double(ticks - 1)
                var p = Path()
                p.move(to: CGPoint(x: x, y: i == ticks / 2 ? 0 : 2))
                p.addLine(to: CGPoint(x: x, y: size.height))
                ctx.stroke(p, with: .color(TetherTheme.text3), lineWidth: 1)
            }
            let x = size.width * fraction
            ctx.fill(Path(roundedRect: CGRect(x: x - 1.5, y: 0, width: 3, height: size.height), cornerRadius: 1),
                     with: .color(isSelected ? TetherTheme.accent : TetherTheme.text))
        }
        .frame(width: 72, height: 7)
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(options, id: \.self) { value in
                        Button {
                            pick(value)
                            showList = false
                        } label: {
                            Text(control.label(value))
                                .font(.system(size: 13, weight: value == shown ? .semibold : .regular))
                                .monospacedDigit()
                                .foregroundStyle(value == shown ? TetherTheme.accent : TetherTheme.text)
                                .frame(maxWidth: .infinity).frame(height: 26)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(value)
                    }
                }
                .padding(.vertical, 6)
            }
            .frame(width: 112, height: min(280, CGFloat(options.count) * 26 + 12))
            .onAppear { if let shown { proxy.scrollTo(shown, anchor: .center) } }
        }
    }
}
