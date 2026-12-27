import AppKit
import CmuxRemoteLayerKit
import SwiftUI

// `--glass`: Liquid Glass in a pane instead of the input sample (PROTOCOL.md, "The pane's background"). The top band
// puts glass over the helper's own stripes; the rest puts the same glass over nothing of the helper's, where it samples
// what cmux draws under the pane. The root is clear. Glass draws its inactive look here, as in any window that is not
// key (PROTOCOL.md, "The pane's background").

@available(macOS 26, *)
struct SampleGlassView: View {
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // A link opens as one clicked in a cmux terminal does (PROTOCOL.md, "Links").
            if let url = URL(string: "https://github.com/manaflow-ai/cmux/blob/feat-cmux-next/Packages/Shared/CmuxRemoteLayerKit/PROTOCOL.md#links") {
                Link("Pane protocol", destination: url)
            }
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
            Text("System accent colors go grey in a pane; a fill you draw keeps its color").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Text("tint").padding(.horizontal, 12).padding(.vertical, 7).glassEffect(.regular.tint(.blue), in: Capsule())
                Text("interactive").padding(.horizontal, 12).padding(.vertical, 7).glassEffect(.regular.interactive(), in: Capsule())
                Button("Prominent tint") { }.buttonStyle(.glassProminent).tint(.blue)
                Button("Filled") { }.buttonStyle(.borderedProminent).tint(.blue)
                Button("Own fill") { }.buttonStyle(OwnFillButtonStyle(fill: .blue))
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// A button that draws its own fill: not a system accent, so it keeps its color in a pane, where glass and system
/// controls draw their inactive look (PROTOCOL.md, "The pane's background").
struct OwnFillButtonStyle: ButtonStyle {
    let fill: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 10).padding(.vertical, 4)
            .foregroundStyle(.white)
            .background(fill.opacity(configuration.isPressed ? 0.75 : 1), in: Capsule())
    }
}

enum SampleGlass {
    /// The glass pane's surface, or nil before macOS 26 (no Liquid Glass there): the input sample shows instead.
    /// `opaqueCanvas` (`--opaque-canvas`) paints the canvas with the theme's background, as the SDK did before its canvas
    /// was clear: the glass then samples that flat color, for a before and after in one build.
    @MainActor
    static func surface(opaqueCanvas: Bool = false) -> RemoteLayerSurface? {
        guard #available(macOS 26, *) else { return nil }
        let surface = RemoteLayerSurface(rootView: SampleGlassView())
        if opaqueCanvas { surface.onTheme = { [weak surface] in surface?.backgroundColor = $0.background } }
        surface.setTitle("Glass")
        return surface
    }
}
