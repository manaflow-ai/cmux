import AppKit
import CmuxRemoteLayerKit
import SwiftUI

// `--glass`: Liquid Glass in a pane instead of the input sample (PROTOCOL.md, "The pane's background"). The top band
// puts glass over the helper's own stripes; the rest puts the same glass over nothing of the helper's, where it samples
// what cmux draws under the pane. The root is clear, and the pane's focus drives `controlActiveState`, which SwiftUI
// otherwise reads from the helper's window (never key), so glass buttons draw their active look.

@MainActor
final class SampleGlassState: ObservableObject {
    @Published var focused = false
}

@available(macOS 26, *)
struct SampleGlassView: View {
    @ObservedObject var state: SampleGlassState
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Glass over the helper's own content").font(.caption).foregroundStyle(.secondary)
            ZStack {
                HStack(spacing: 0) {
                    ForEach(0..<12, id: \.self) { index in
                        Rectangle().fill([Color.red, .orange, .yellow, .green, .blue, .purple][index % 6])
                    }
                }
                .frame(height: 72)
                Text("glassEffect over stripes").padding(.horizontal, 14).padding(.vertical, 8)
                    .glassEffect(.regular, in: Capsule())
            }
            Text("Glass over the pane's background").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                TextField("Search", text: $query).textFieldStyle(.plain).frame(width: 180)
                    .padding(.horizontal, 12).padding(.vertical, 7).glassEffect(.regular, in: Capsule())
                Button { } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.glass)
                Button("Prominent") { }.buttonStyle(.glassProminent)
            }
            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    ForEach(["Gmail", "Build", "Upstream"], id: \.self) { title in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(title).font(.caption).foregroundStyle(.secondary)
                            Text("status card").font(.headline)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .environment(\.controlActiveState, state.focused ? .key : .active)
    }
}

enum SampleGlass {
    /// The glass pane's surface, or nil before macOS 26 (no Liquid Glass there): the input sample shows instead.
    /// `opaqueCanvas` (`--opaque-canvas`) paints the canvas with the theme's background, as the SDK did before its canvas
    /// was clear: the glass then samples that flat color, for a before and after in one build.
    @MainActor
    static func surface(opaqueCanvas: Bool = false) -> RemoteLayerSurface? {
        guard #available(macOS 26, *) else { return nil }
        let state = SampleGlassState()
        let surface = RemoteLayerSurface(view: NSHostingView(rootView: SampleGlassView(state: state)))
        surface.onFocus = { state.focused = $0 }
        if opaqueCanvas { surface.onTheme = { [weak surface] in surface?.backgroundColor = $0.background } }
        surface.setTitle("Glass")
        return surface
    }
}
