#if os(iOS)
import CmuxMobileModel
import SwiftUI

/// One card's content over its ground. Every number comes from `year`. A card is one sentence with
/// one giant thing in it: a number, a day, a name.
struct WrappedCardView: View {
    let card: WrappedCard
    let year: WrappedYear
    let palette: WrappedPalette

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch card {
            case .intro: IntroCard(year: year, palette: palette)
            case .fresh: FreshCard(year: year, palette: palette)
            case .agents: AgentsCard(year: year, palette: palette)
            case .turns: TurnsCard(year: year, palette: palette)
            case .rhythm: RhythmCard(year: year, palette: palette)
            case .busiestDay: BusiestDayCard(year: year, palette: palette)
            case .streak: StreakCard(year: year, palette: palette)
            case .clock: ClockCard(year: year, palette: palette)
            case .projects: RankCard(lead: wl("Your top projects"), ranks: year.projects, unit: .sessions, palette: palette)
            case .harnesses: RankCard(lead: wl("Your top agents"), ranks: year.agents, unit: .share, palette: palette)
            case .models: RankCard(lead: wl("Your top models"), ranks: year.models, unit: .share, palette: palette)
            case .pullRequests: PullRequestsCard(year: year, palette: palette)
            case .firstChat: FirstChatCard(year: year, palette: palette)
            case .setup: SetupCard(year: year, palette: palette)
            case .summary: EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Pushes a card's content to the bottom of the screen, where a story's words sit.
private struct Bottom<Content: View>: View {
    var spacing: CGFloat = 14
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            Spacer(minLength: 40)
            content
        }
    }
}

// MARK: - Cards

private struct IntroCard: View {
    let year: WrappedYear
    let palette: WrappedPalette

    var body: some View {
        Bottom(spacing: 0) {
            WrappedLine(text: wl("Your"), palette: palette).wrappedRise(0)
            Text(verbatim: String(year.year))
                .font(.system(size: 220, weight: .black).width(.compressed))
                .foregroundStyle(palette.accent)
                .lineLimit(1)
                .minimumScaleFactor(0.4)
                .padding(.vertical, -18)
                .wrappedRise(1)
            WrappedLine(text: wl("in cmux."), palette: palette).wrappedRise(2)
            WrappedAside(text: year.isEmpty ? wl("Let's see where you're starting.") : wl("Every agent, every project, every late night."),
                         palette: palette)
                .padding(.top, 22)
                .wrappedRise(3)
        }
    }
}

private struct FreshCard: View {
    let year: WrappedYear
    let palette: WrappedPalette

    var body: some View {
        Bottom {
            Text(wl("Day one."))
                .font(.system(size: 120, weight: .black).width(.compressed))
                .foregroundStyle(palette.accent)
                .lineLimit(1)
                .minimumScaleFactor(0.4)
                .wrappedRise(0)
            WrappedLine(text: wl("No agent sessions from \(String(year.year)) yet."), palette: palette, size: .title).wrappedRise(1)
            WrappedAside(text: wl("Start one in any workspace, from your Mac or from here. This is where it all gets counted."), palette: palette)
                .wrappedRise(2)
        }
    }
}

private struct AgentsCard: View {
    let year: WrappedYear
    let palette: WrappedPalette

    var body: some View {
        Bottom(spacing: 4) {
            WrappedLine(text: wl("This year you put"), palette: palette, size: .title).wrappedRise(0)
            WrappedCounter(value: year.allSessions, palette: palette)
            WrappedLine(text: wl("agents to work."), palette: palette).wrappedRise(2)
            WrappedAside(text: year.agentSpawned > 0
                         ? wl("You started \(year.chats.formatted()). Your agents started the other \(year.agentSpawned.formatted()) on their own.")
                         : wl("Every one of them started by you."), palette: palette)
                .padding(.top, 14)
                .wrappedRise(3)
        }
    }
}

private struct TurnsCard: View {
    let year: WrappedYear
    let palette: WrappedPalette

    var body: some View {
        Bottom(spacing: 4) {
            WrappedLine(text: wl("You went back and forth"), palette: palette, size: .title).wrappedRise(0)
            WrappedCounter(value: year.turns, palette: palette, color: palette.ink)
            WrappedLine(text: wl("times."), palette: palette).wrappedRise(2)
            if let longest = year.longestChat {
                WrappedSticker(palette: palette, tilt: -3) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(wl("Longest chat: \(longest.turns.formatted()) turns"))
                            .font(.subheadline.weight(.heavy))
                        Text(verbatim: "“\(longest.title)”")
                            .font(.title2.weight(.black).width(.condensed))
                            .lineLimit(3)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.top, 22)
            }
        }
    }
}

private struct RhythmCard: View {
    let year: WrappedYear
    let palette: WrappedPalette
    @State private var grown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let peak = year.busiestMonth ?? 0
        let maxValue = max(1, year.months.max() ?? 1)
        let symbols = Calendar.current.veryShortMonthSymbols
        Bottom(spacing: 10) {
            WrappedLine(text: wl("\(Calendar.current.monthSymbols[peak]) was your month."), palette: palette).wrappedRise(0)
            WrappedAside(text: wl("\(year.months[peak].formatted()) agent sessions in \(Calendar.current.monthSymbols[peak]) alone."),
                         palette: palette)
                .wrappedRise(1)
            HStack(alignment: .bottom, spacing: 5) {
                ForEach(0..<12, id: \.self) { month in
                    VStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(month == peak ? palette.accent : palette.ink)
                            .frame(height: grown ? max(10, 260 * CGFloat(year.months[month]) / CGFloat(maxValue)) : 10)
                            .animation(reduceMotion ? nil : .spring(duration: 0.7, bounce: 0.35).delay(0.25 + 0.045 * Double(month)), value: grown)
                        Text(verbatim: symbols[month])
                            .font(.footnote.weight(.black))
                            .foregroundStyle(palette.ink)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 290, alignment: .bottom)
            .padding(.top, 18)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(wl("Sessions per month")))
            .accessibilityValue(Text((0..<12).map { "\(Calendar.current.shortMonthSymbols[$0]) \(year.months[$0])" }.joined(separator: ", ")))
        }
        .onAppear { grown = true }
    }
}

private struct BusiestDayCard: View {
    let year: WrappedYear
    let palette: WrappedPalette

    var body: some View {
        if let day = year.busiestDay {
            Bottom(spacing: 0) {
                WrappedLine(text: wl("Your busiest day was"), palette: palette, size: .title).wrappedRise(0)
                Text(day.date.formatted(.dateTime.month(.abbreviated)).uppercased())
                    .font(.system(size: 150, weight: .black).width(.compressed))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.4)
                    .padding(.bottom, -36)
                    .wrappedRise(1)
                Text(day.date.formatted(.dateTime.day()))
                    .font(.system(size: 220, weight: .black).width(.compressed))
                    .foregroundStyle(palette.accent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.4)
                    .wrappedRise(2)
                WrappedLine(text: wl("A \(day.date.formatted(.dateTime.weekday(.wide))). \(day.sessions.formatted()) agent sessions."),
                            palette: palette, size: .title2)
                    .wrappedRise(3)
                if let weekday = year.busiestWeekday {
                    WrappedAside(text: wl("All year, \(Calendar.current.weekdaySymbols[weekday])s were your busiest."), palette: palette)
                        .padding(.top, 10)
                        .wrappedRise(4)
                }
            }
        }
    }
}

private struct StreakCard: View {
    let year: WrappedYear
    let palette: WrappedPalette

    var body: some View {
        if let streak = year.longestStreak {
            Bottom(spacing: 4) {
                WrappedCounter(value: streak.days, palette: palette)
                WrappedLine(text: wl("days in a row."), palette: palette).wrappedRise(1)
                WrappedAside(text: wl("\(streak.start.formatted(.dateTime.month(.abbreviated).day())) to \(streak.end.formatted(.dateTime.month(.abbreviated).day())). You showed up \(year.activeDays.formatted()) days this year."),
                             palette: palette)
                    .padding(.top, 8)
                    .wrappedRise(2)
                DayGrid(grid: year.dayGrid, palette: palette)
                    .padding(.top, 20)
                    .wrappedRise(3)
            }
        }
    }
}

/// The year as squares: a column per week, a square per day, the days you showed up filled in.
private struct DayGrid: View {
    let grid: [Bool]
    let palette: WrappedPalette
    @State private var revealed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Canvas { context, size in
            let columns = Int(ceil(Double(grid.count) / 7))
            let gap: CGFloat = 2.5
            let cell = min((size.width - gap * CGFloat(columns - 1)) / CGFloat(columns), (size.height - gap * 6) / 7)
            for (index, active) in grid.enumerated() {
                let rect = CGRect(x: CGFloat(index / 7) * (cell + gap), y: CGFloat(index % 7) * (cell + gap), width: cell, height: cell)
                context.fill(Path(roundedRect: rect, cornerRadius: cell * 0.2),
                             with: .color(active ? palette.accent : palette.ink.opacity(0.16)))
            }
        }
        .frame(height: 96)
        .mask(alignment: .leading) {
            GeometryReader { proxy in
                Rectangle().frame(width: revealed ? proxy.size.width : 0)
            }
        }
        .onAppear {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 1.2).delay(0.5)) { revealed = true }
        }
        .accessibilityHidden(true)
    }
}

private struct ClockCard: View {
    let year: WrappedYear
    let palette: WrappedPalette

    var body: some View {
        if let peak = year.peakHour {
            let persona = WrappedDeck.persona(peakHour: peak)
            Bottom(spacing: 12) {
                HourDial(hours: year.hours, peak: peak, palette: palette)
                    .frame(maxWidth: 250, maxHeight: 250)
                    .frame(maxWidth: .infinity, alignment: .leading)
                WrappedLine(text: wl("You're a"), palette: palette, size: .title).wrappedRise(1)
                WrappedSticker(palette: palette, tilt: -5) {
                    Text(persona.title)
                        .font(.system(size: 46, weight: .black).width(.compressed))
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                }
                WrappedAside(text: wl("Most of your agents started around \(hourText(peak)). \(persona.line)"), palette: palette)
                    .padding(.top, 10)
                    .wrappedRise(3)
            }
        }
    }

    private func hourText(_ hour: Int) -> String {
        Calendar.current.date(from: DateComponents(hour: hour))?.formatted(.dateTime.hour()) ?? "\(hour):00"
    }
}

/// A 24-hour sunburst: a thick ray per hour, as long as the sessions started then, the peak in the pop color.
private struct HourDial: View {
    let hours: [Int]
    let peak: Int
    let palette: WrappedPalette
    @State private var progress: Double = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let maxValue = Double(max(1, hours.max() ?? 1))
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) / 2
            let inner = radius * 0.22
            context.fill(Path(ellipseIn: CGRect(x: center.x - inner * 0.8, y: center.y - inner * 0.8, width: inner * 1.6, height: inner * 1.6)),
                         with: .color(palette.ink))
            for hour in 0..<24 {
                let angle = (Double(hour) / 24) * 2 * .pi - .pi / 2
                let length = (radius - inner) * (0.1 + 0.9 * Double(hours[hour]) / maxValue)
                var path = Path()
                path.move(to: CGPoint(x: center.x + inner * cos(angle), y: center.y + inner * sin(angle)))
                path.addLine(to: CGPoint(x: center.x + (inner + length) * cos(angle), y: center.y + (inner + length) * sin(angle)))
                context.stroke(path, with: .color(hour == peak ? palette.accent : palette.ink),
                               style: StrokeStyle(lineWidth: hour == peak ? 16 : 10, lineCap: .round))
            }
        }
        .aspectRatio(1, contentMode: .fit)
        // A Canvas draws its last state, never the frames between: the burst grows and spins into place as a whole.
        .scaleEffect(0.2 + 0.8 * progress)
        .rotationEffect(.degrees(-160 * (1 - progress)))
        .opacity(progress)
        .onAppear {
            if reduceMotion {
                progress = 1
            } else {
                withAnimation(.spring(duration: 1.0, bounce: 0.35).delay(0.1)) { progress = 1 }
            }
        }
        .accessibilityHidden(true)
    }
}

/// A top-five list: giant numerals, the #1 biggest.
private struct RankCard: View {
    enum Unit { case sessions, share }

    let lead: String
    let ranks: [WrappedRank]
    let unit: Unit
    let palette: WrappedPalette
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Bottom(spacing: 6) {
            WrappedLine(text: lead, palette: palette, size: .title).wrappedRise(0)
                .padding(.bottom, 10)
            ForEach(Array(ranks.enumerated()), id: \.element.id) { index, rank in
                row(index: index, rank: rank)
                    .wrappedRise(1 + index)
            }
        }
    }

    private func row(index: Int, rank: WrappedRank) -> some View {
        let first = index == 0
        let value = unit == .share ? rank.share.formatted(.percent.precision(.fractionLength(0))) : wl("\(rank.count.formatted()) sessions")
        return HStack(alignment: .center, spacing: 14) {
            Text(verbatim: "\(index + 1)")
                .font(.system(size: first ? 96 : 54, weight: .black).width(.compressed))
                .foregroundStyle(first ? palette.accent : palette.ink)
                .frame(minWidth: first ? 54 : 34, alignment: .leading)
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: rank.name)
                    .font(.system(first ? .largeTitle : .title2).weight(.black).width(.condensed))
                    .foregroundStyle(palette.ink)
                    .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                    .minimumScaleFactor(0.6)
                    .truncationMode(.middle)
                Text(value)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(palette.secondaryInk)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(index + 1). \(rank.name)"))
        .accessibilityValue(Text(value))
    }
}

private struct PullRequestsCard: View {
    let year: WrappedYear
    let palette: WrappedPalette

    var body: some View {
        Bottom(spacing: 4) {
            WrappedLine(text: wl("Your agents opened"), palette: palette, size: .title).wrappedRise(0)
            WrappedCounter(value: year.pullRequests, palette: palette)
            WrappedLine(text: year.pullRequests == 1 ? wl("pull request.") : wl("pull requests."), palette: palette).wrappedRise(2)
            if let repo = year.topPullRequestRepo {
                WrappedAside(text: wl("Most of them landed in \(repo.name)."), palette: palette)
                    .padding(.top, 12)
                    .wrappedRise(3)
            }
        }
    }
}

private struct FirstChatCard: View {
    let year: WrappedYear
    let palette: WrappedPalette

    var body: some View {
        if let first = year.firstChat {
            Bottom(spacing: 12) {
                WrappedLine(text: wl("It all started on \(first.date.formatted(.dateTime.month(.wide).day())) with"), palette: palette, size: .title)
                    .wrappedRise(0)
                WrappedSticker(palette: palette, tilt: 2.5) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(verbatim: "“\(first.title)”")
                            .font(.system(size: 36, weight: .black).width(.condensed))
                            .fixedSize(horizontal: false, vertical: true)
                        Text(verbatim: first.harness)
                            .font(.headline.weight(.heavy))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 8)
                WrappedAside(text: wl("\(year.allSessions.formatted()) agent sessions later, here you are."), palette: palette)
                    .wrappedRise(3)
            }
        }
    }
}

private struct SetupCard: View {
    let year: WrappedYear
    let palette: WrappedPalette

    var body: some View {
        let snapshot = year.snapshot
        let lines: [String] = [
            snapshot.macs > 0 ? (snapshot.macs == 1 ? wl("1 Mac.") : wl("\(snapshot.macs.formatted()) Macs.")) : nil,
            snapshot.workspaces > 0 ? (snapshot.workspaces == 1 ? wl("1 workspace.") : wl("\(snapshot.workspaces.formatted()) workspaces.")) : nil,
            snapshot.terminals > 0 ? (snapshot.terminals == 1 ? wl("1 terminal.") : wl("\(snapshot.terminals.formatted()) terminals.")) : nil,
            snapshot.agentTabs > 0 ? (snapshot.agentTabs == 1 ? wl("1 agent tab.") : wl("\(snapshot.agentTabs.formatted()) agent tabs.")) : nil,
            snapshot.browsers > 0 ? (snapshot.browsers == 1 ? wl("1 browser tab.") : wl("\(snapshot.browsers.formatted()) browser tabs.")) : nil,
        ].compactMap { $0 }
        Bottom(spacing: 0) {
            WrappedLine(text: wl("You end \(String(year.year)) with"), palette: palette, size: .title).wrappedRise(0)
                .padding(.bottom, 12)
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                Text(line)
                    .font(.system(size: 54, weight: .black).width(.compressed))
                    .foregroundStyle(index.isMultiple(of: 2) ? palette.ink : palette.accent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .wrappedRise(1 + index)
            }
        }
    }
}
#endif
