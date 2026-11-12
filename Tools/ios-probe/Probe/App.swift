import SwiftUI

@main
struct ProbeApp: App {
    var body: some Scene { WindowGroup { ProbeView() } }
}

struct ProbeView: View {
    @State private var text = "Running…"
    var body: some View {
        ScrollView { Text(text).font(.system(size: 12, design: .monospaced)).padding().frame(maxWidth: .infinity, alignment: .leading) }
            .task {
                let dir = Bundle.main.bundlePath + "/sdk-ios"
                // Off the main thread: the SDK's USB list fills on the main run loop.
                let result = await Task.detached { String(cString: fx_probe(dir)) }.value
                text = result
            }
    }
}
