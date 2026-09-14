import Foundation

/// The liveview toolbar as data: which controls exist, how they are
/// grouped, and the word each one shows. The app builds its buttons from
/// this so a unit test can refuse duplicate or misleading labels before
/// they reach the screen.
public enum LiveToolbarItem: String, CaseIterable {
    case zoomCrop, aspectGuide, grid, center, level, afGrid, afBoxSize, freeze, onion
    case peaking, falseColor, zebra, shadowZebra, histogram, waveform, vectorscope, rgbIsolate
    case undo, snapshot, screenshot, autoDownload
}

public struct ToolbarGroup: Equatable {
    public let name: String
    public let items: [LiveToolbarItem]
    public init(name: String, items: [LiveToolbarItem]) { self.name = name; self.items = items }
}

public enum BottomBarItem: String, CaseIterable {
    case aeLock, afLock, mfNear, mfFine, mfFar, shutter, movie, moreMenu, syncNow, test
}

public enum ToolbarLayout {
    public static let groups: [ToolbarGroup] = [
        ToolbarGroup(name: "View", items: [.zoomCrop, .aspectGuide, .grid, .center, .level, .afGrid, .afBoxSize, .freeze, .onion]),
        ToolbarGroup(name: "Focus & exposure aids", items: [.peaking, .falseColor, .zebra, .shadowZebra, .histogram, .waveform, .vectorscope, .rgbIsolate]),
        ToolbarGroup(name: "Settings & files", items: [.undo, .snapshot, .screenshot, .autoDownload]),
    ]

    /// Base label of a toolbar control (state suffixes are added by the app).
    public static func label(_ item: LiveToolbarItem) -> String {
        switch item {
        case .zoomCrop: return "2.5×"
        case .aspectGuide: return "ASP"
        case .grid: return "GRID"
        case .center: return "CTR"
        case .level: return "LVL"
        case .afGrid: return "AFGRID"
        case .afBoxSize: return "AF"
        case .freeze: return "FREEZE"
        case .onion: return "ONION"
        case .peaking: return "PEAK"
        case .falseColor: return "FC"
        case .zebra: return "ZEBRA"
        case .shadowZebra: return "SHDZ"
        case .histogram: return "HIST"
        case .waveform: return "WFM"
        case .vectorscope: return "VECT"
        case .rgbIsolate: return "RGB"
        case .undo: return "↶ UNDO"
        case .snapshot: return "SNAP"
        case .screenshot: return "📸"
        case .autoDownload: return "AUTO↓"
        }
    }

    /// The TEST auto-tester lives in the more-menu's Diagnostics section,
    /// not next to the shutter.
    public static let bottomBar: [BottomBarItem] = [.aeLock, .afLock, .mfNear, .mfFine, .mfFar, .shutter, .movie, .moreMenu, .syncNow]

    public static func label(_ item: BottomBarItem) -> String {
        switch item {
        case .aeLock: return "AE-L"
        case .afLock: return "AF-L"
        case .mfNear: return "NEAR ◀◀"
        case .mfFine: return "◀ ▶"
        case .mfFar: return "▶▶ FAR"
        case .shutter: return "PHOTO"
        case .movie: return "MOVIE"
        case .moreMenu: return "MORE"
        case .syncNow: return "SYNC"
        case .test: return "TEST"
        }
    }
}
