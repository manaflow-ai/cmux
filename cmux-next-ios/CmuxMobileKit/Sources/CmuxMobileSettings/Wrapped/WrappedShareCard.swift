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
        ZStack {
            WrappedBackground(palette: palette, animated: false)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Text(verbatim: "❯").foregroundStyle(palette.accent)
                    Text(verbatim: "cmux wrapped").foregroundStyle(palette.ink)
                    Spacer()
                    Text(verbatim: String(year.year)).foregroundStyle(palette.secondaryInk)
                }
                .font(.system(size: 15, weight: .bold, design: .monospaced))
                Spacer(minLength: 18)
                if year.isEmpty {
                    Text(wl("Day one."))
                        .font(.system(size: 76, weight: .black).width(.compressed))
                        .foregroundStyle(palette.ink)
                    Text(wl("My cmux year starts now."))
                        .font(.system(size: 22, weight: .bold).width(.condensed))
                        .foregroundStyle(palette.secondaryInk)
                    Spacer(minLength: 18)
                    if !year.snapshot.isEmpty {
                        statsGrid(palette: palette, stats: [
                            (year.snapshot.macs, wl("Macs")), (year.snapshot.workspaces, wl("workspaces")),
                            (year.snapshot.terminals, wl("terminals")), (year.snapshot.agentTabs, wl("agent tabs")),
                        ])
                    }
                } else {
                    Text(year.allSessions, format: .number)
                        .font(.system(size: 96, weight: .black).width(.compressed))
                        .monospacedDigit()
                        .minimumScaleFactor(0.5)
                        .lineLimit(1)
                        .foregroundStyle(palette.ink)
                    Text(wl("agents put to work"))
                        .font(.system(size: 22, weight: .bold).width(.condensed))
                        .foregroundStyle(palette.secondaryInk)
                    Spacer(minLength: 18)
                    statsGrid(palette: palette, stats: [
                        (year.turns, wl("turns")), (year.activeDays, wl("active days")),
                        (year.longestStreak?.days ?? 0, wl("day streak")), (year.pullRequests, wl("pull requests")),
                    ].filter { $0.0 > 0 })
                    Spacer(minLength: 16)
                    VStack(alignment: .leading, spacing: 10) {
                        if let project = year.projects.first { line(wl("Top project"), project.name, palette: palette, mono: true) }
                        if let agent = year.agents.first { line(wl("Top agent"), agent.name, palette: palette, mono: false) }
                        if let peak = year.peakHour { line(wl("Persona"), WrappedDeck.persona(peakHour: peak).title, palette: palette, mono: false) }
                    }
                    Spacer(minLength: 16)
                    MonthStrip(months: year.months, palette: palette)
                }
                Spacer(minLength: 14)
                HStack {
                    Text(verbatim: "cmux.com")
                    Spacer()
                    Text(verbatim: "#cmuxwrapped")
                }
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.secondaryInk)
            }
            .padding(28)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .environment(\.colorScheme, scheme)
    }

    private func statsGrid(palette: WrappedPalette, stats: [(Int, String)]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 14) {
            ForEach(Array(stride(from: 0, to: stats.count, by: 2)), id: \.self) { row in
                GridRow {
                    ForEach(row..<min(row + 2, stats.count), id: \.self) { index in
                        VStack(alignment: .leading, spacing: 0) {
                            Text(stats[index].0, format: .number)
                                .font(.system(size: 34, weight: .black).width(.condensed))
                                .monospacedDigit()
                                .foregroundStyle(palette.ink)
                            Text(stats[index].1)
                                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.secondaryInk)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private func line(_ label: String, _ value: String, palette: WrappedPalette, mono: Bool) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.secondaryInk)
                .frame(width: 104, alignment: .leading)
            Text(verbatim: value)
                .font(mono ? .system(size: 18, weight: .bold, design: .monospaced) : .system(size: 18, weight: .bold))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
    }
}

/// Twelve small bars, one per month.
private struct MonthStrip: View {
    let months: [Int]
    let palette: WrappedPalette

    var body: some View {
        let maxValue = CGFloat(max(1, months.max() ?? 1))
        HStack(alignment: .bottom, spacing: 4) {
            ForEach(0..<12, id: \.self) { month in
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(months[month] == months.max() ? palette.accent : palette.ink.opacity(0.28))
                    .frame(height: max(3, 44 * CGFloat(months[month]) / maxValue))
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(height: 44, alignment: .bottom)
    }
}

/// The share card rendered as an image.
@MainActor
enum WrappedShareImage {
    static func render(year: WrappedYear, scheme: ColorScheme) -> UIImage? {
        // still-renderer-allow: the share card is Text, shapes, a MeshGradient and a Canvas (no UIKit-drawn view, no
        // ScrollView or containerRelativeFrame) at a fixed size, and it sets the one environment value it reads (its scheme).
        let renderer = ImageRenderer(content: WrappedShareCard(year: year, scheme: scheme))
        renderer.scale = 3
        renderer.proposedSize = ProposedViewSize(WrappedShareCard.size)
        return renderer.uiImage
    }
}
#endif
