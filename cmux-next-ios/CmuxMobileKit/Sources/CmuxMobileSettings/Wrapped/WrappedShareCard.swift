#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

/// The year on one 9:16 card, the image the person shares. Drawn at a fixed 360×640 point size and
/// rendered at 3× (1080×1920), so it looks the same whatever the phone or text size.
struct WrappedShareCard: View {
    let year: WrappedYear
    let scheme: ColorScheme

    static let size = CGSize(width: 360, height: 640)

    var body: some View {
        let palette = WrappedPalette.of(.summary, scheme: scheme)
        ZStack(alignment: .topLeading) {
            palette.base
            Circle().fill(palette.shape)
                .frame(width: 330, height: 330)
                .position(x: 330, y: 60)
            Capsule().fill(palette.shapeAlt)
                .frame(width: 70, height: 230)
                .rotationEffect(.degrees(28))
                .position(x: 330, y: 610)
            VStack(alignment: .leading, spacing: 0) {
                Text(wl("cmux Wrapped"))
                    .font(.system(size: 17, weight: .black).width(.expanded))
                    .foregroundStyle(palette.onAccent)
                Text(verbatim: String(year.year))
                    .font(.system(size: 64, weight: .black).width(.compressed))
                    .foregroundStyle(palette.onAccent)
                    .padding(.top, -6)
                Spacer(minLength: 10)
                if year.isEmpty {
                    Text(wl("Day one."))
                        .font(.system(size: 104, weight: .black).width(.compressed))
                        .foregroundStyle(palette.accent)
                    Text(wl("My cmux year starts now."))
                        .font(.system(size: 24, weight: .black).width(.expanded))
                        .foregroundStyle(palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 14)
                    statsRow(palette: palette, stats: [
                        (year.snapshot.macs, wl("Macs")), (year.snapshot.workspaces, wl("workspaces")),
                        (year.snapshot.terminals, wl("terminals")),
                    ].filter { $0.0 > 0 })
                } else {
                    Text(year.allSessions, format: .number)
                        .font(.system(size: 118, weight: .black).width(.compressed))
                        .minimumScaleFactor(0.5)
                        .lineLimit(1)
                        .foregroundStyle(palette.accent)
                    Text(wl("agents put to work"))
                        .font(.system(size: 22, weight: .black).width(.expanded))
                        .foregroundStyle(palette.ink)
                        .padding(.top, -8)
                    Spacer(minLength: 14)
                    VStack(alignment: .leading, spacing: 10) {
                        if let project = year.projects.first { line(wl("Top project"), project.name, palette: palette) }
                        if let agent = year.agents.first { line(wl("Top agent"), agent.name, palette: palette) }
                        if let peak = year.peakHour { line(wl("Persona"), WrappedDeck.persona(peakHour: peak).title, palette: palette) }
                    }
                    Spacer(minLength: 14)
                    statsRow(palette: palette, stats: [
                        (year.turns, wl("turns")), (year.longestStreak?.days ?? 0, wl("day streak")),
                        (year.pullRequests, wl("pull requests")),
                    ].filter { $0.0 > 0 })
                }
                Spacer(minLength: 14)
                Text(verbatim: "cmux.com")
                    .font(.system(size: 13, weight: .black).width(.expanded))
                    .foregroundStyle(palette.secondaryInk)
            }
            .padding(28)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .clipped()
        .environment(\.colorScheme, scheme)
    }

    private func statsRow(palette: WrappedPalette, stats: [(Int, String)]) -> some View {
        HStack(alignment: .top, spacing: 16) {
            ForEach(Array(stats.enumerated()), id: \.offset) { _, stat in
                VStack(alignment: .leading, spacing: 0) {
                    Text(stat.0, format: .number)
                        .font(.system(size: 36, weight: .black).width(.compressed))
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .foregroundStyle(palette.ink)
                    Text(stat.1)
                        .font(.system(size: 12, weight: .heavy))
                        .foregroundStyle(palette.secondaryInk)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func line(_ label: String, _ value: String, palette: WrappedPalette) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(label)
                .font(.system(size: 12, weight: .heavy))
                .foregroundStyle(palette.secondaryInk)
            Text(verbatim: value)
                .font(.system(size: 30, weight: .black).width(.condensed))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
        }
    }
}

/// The share card rendered as an image.
@MainActor
enum WrappedShareImage {
    static func render(year: WrappedYear, scheme: ColorScheme) -> UIImage? {
        // still-renderer-allow: the share card is Text and solid shapes (no UIKit-drawn view, no
        // ScrollView or containerRelativeFrame) at a fixed size, and it sets the one environment value it reads (its scheme).
        let renderer = ImageRenderer(content: WrappedShareCard(year: year, scheme: scheme))
        renderer.scale = 3
        renderer.proposedSize = ProposedViewSize(WrappedShareCard.size)
        return renderer.uiImage
    }
}
#endif
