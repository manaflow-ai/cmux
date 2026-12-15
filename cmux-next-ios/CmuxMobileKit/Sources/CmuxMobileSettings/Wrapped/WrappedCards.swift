#if os(iOS)
import CmuxMobileModel
import SwiftUI

/// One card's content over its ground. Every number comes from `year`.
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
            case .projects: RankCard(eyebrow: wl("top projects"), headline: projectsHeadline, ranks: year.projects,
                                     unit: .sessions, palette: palette, mono: true)
            case .harnesses: RankCard(eyebrow: wl("top agents"), headline: agentsHeadline, ranks: year.agents,
                                      unit: .share, palette: palette, mono: false)
            case .models: RankCard(eyebrow: wl("top models"), headline: modelsHeadline, ranks: year.models,
                                   unit: .share, palette: palette, mono: true)
            case .pullRequests: PullRequestsCard(year: year, palette: palette)
            case .firstChat: FirstChatCard(year: year, palette: palette)
            case .setup: SetupCard(year: year, palette: palette)
            case .summary: EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var projectsHeadline: String {
        guard let top = year.projects.first else { return "" }
        return year.projectCount > 1
            ? wl("\(top.name) led \(year.projectCount) projects.")
            : wl("All in on \(top.name).")
    }

    private var agentsHeadline: String {
        guard let top = year.agents.first else { return "" }
        return year.agents.count > 1 ? wl("\(top.name) was your go-to.") : wl("You and \(top.name), all year.")
    }

    private var modelsHeadline: String {
        guard let top = year.models.first else { return "" }
        return wl("\(top.name) did the heavy lifting.")
    }
}

/// The big line under an eyebrow.
private struct Headline: View {
    let text: String
    let palette: WrappedPalette

    var body: some View {
        Text(text)
            .font(.system(.largeTitle, design: .default).weight(.heavy).width(.condensed))
            .foregroundStyle(palette.ink)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct CardBody: View {
    let text: String
    let palette: WrappedPalette

    var body: some View {
        Text(text)
            .font(.title3.weight(.medium))
            .foregroundStyle(palette.secondaryInk)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Cards

private struct IntroCard: View {
    let year: WrappedYear
    let palette: WrappedPalette
    @State private var typed = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var command: String { "cmux wrapped --year \(year.year)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 8) {
                Text(verbatim: "❯").foregroundStyle(palette.accent)
                Text(verbatim: String(command.prefix(typed)))
                    .foregroundStyle(palette.ink)
                Cursor(palette: palette)
            }
            .font(.system(.title3, design: .monospaced).weight(.semibold))
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(command))
            Text(verbatim: String(year.year))
                .font(.system(size: 150, weight: .black).width(.compressed))
                .minimumScaleFactor(0.4)
                .lineLimit(1)
                .foregroundStyle(LinearGradient(colors: [palette.ink, palette.accent], startPoint: .top, endPoint: .bottom))
                .wrappedRise(4)
            Headline(text: year.isEmpty ? wl("Let's see where you're starting.") : wl("Your year in cmux."), palette: palette)
                .wrappedRise(5)
            CardBody(text: year.isEmpty
                 ? wl("Your Macs, your workspaces, and the year ahead.")
                 : wl("Every agent you ran, every project you touched, and the days you didn't stop."), palette: palette)
                .wrappedRise(6)
        }
        .task {
            if reduceMotion {
                typed = command.count
                return
            }
            for index in 0...command.count {
                typed = index
                try? await Task.sleep(for: .milliseconds(38))
            }
        }
    }
}

/// A blinking block cursor.
private struct Cursor: View {
    let palette: WrappedPalette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.55)) { context in
            let on = reduceMotion || Int(context.date.timeIntervalSinceReferenceDate / 0.55) % 2 == 0
            Rectangle()
                .fill(palette.accent)
                .frame(width: 11, height: 22)
                .opacity(on ? 1 : 0)
        }
        .accessibilityHidden(true)
    }
}

private struct FreshCard: View {
    let year: WrappedYear
    let palette: WrappedPalette

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            WrappedEyebrow(text: wl("day one"), palette: palette).wrappedRise(0)
            Headline(text: wl("Your cmux year starts now."), palette: palette).wrappedRise(1)
            CardBody(text: wl("Your Macs have no agent sessions from \(String(year.year)) yet. Start one from any workspace and it all counts toward your next Wrapped."), palette: palette)
                .wrappedRise(2)
            VStack(alignment: .leading, spacing: 10) {
                TipRow(symbol: "sparkles", text: wl("Start an agent from the + in any workspace."), palette: palette)
                TipRow(symbol: "terminal", text: wl("Run Claude Code or Codex in a terminal."), palette: palette)
                TipRow(symbol: "iphone", text: wl("Answer your agents from here when they need you."), palette: palette)
            }
            .padding(.top, 8)
            .wrappedRise(3)
        }
    }
}

private struct TipRow: View {
    let symbol: String
    let text: String
    let palette: WrappedPalette

    var body: some View {
        Label {
            Text(text).foregroundStyle(palette.ink)
        } icon: {
            Image(systemName: symbol).foregroundStyle(palette.accent)
        }
        .font(.body.weight(.semibold))
    }
}

private struct AgentsCard: View {
    let year: WrappedYear
    let palette: WrappedPalette

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            WrappedEyebrow(text: wl("agent sessions"), palette: palette).wrappedRise(0)
            WrappedCounter(value: year.allSessions, palette: palette)
            Headline(text: wl("agents put to work in \(String(year.year))."), palette: palette).wrappedRise(2)
            CardBody(text: year.agentSpawned > 0
                 ? wl("You started \(year.chats.formatted()) of them. Your agents started the other \(year.agentSpawned.formatted()) themselves.")
                 : wl("Every one of them started by you."), palette: palette)
                .wrappedRise(3)
        }
    }
}

private struct TurnsCard: View {
    let year: WrappedYear
    let palette: WrappedPalette

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            WrappedEyebrow(text: wl("turns"), palette: palette).wrappedRise(0)
            WrappedCounter(value: year.turns, palette: palette)
            Headline(text: wl("back-and-forths with your agents."), palette: palette).wrappedRise(2)
            if year.activeDays > 0 {
                CardBody(text: wl("About \((year.turns / max(1, year.activeDays)).formatted()) a day, on the days you showed up."), palette: palette)
                    .wrappedRise(3)
            }
            if let longest = year.longestChat {
                VStack(alignment: .leading, spacing: 6) {
                    Text(wl("Longest conversation"))
                        .font(.system(.footnote, design: .monospaced).weight(.semibold))
                        .foregroundStyle(palette.secondaryInk)
                    Text(verbatim: "“\(longest.title)”")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(palette.ink)
                        .lineLimit(3)
                    Text(wl("\(longest.turns.formatted()) turns"))
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(palette.accent)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .wrappedRise(4)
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
        VStack(alignment: .leading, spacing: 18) {
            WrappedEyebrow(text: wl("month by month"), palette: palette).wrappedRise(0)
            Headline(text: wl("\(Calendar.current.monthSymbols[peak]) was your peak."), palette: palette).wrappedRise(1)
            CardBody(text: wl("\(year.months[peak].formatted()) agent sessions that month alone."), palette: palette).wrappedRise(2)
            HStack(alignment: .bottom, spacing: 6) {
                ForEach(0..<12, id: \.self) { month in
                    VStack(spacing: 6) {
                        Capsule(style: .continuous)
                            .fill(month == peak ? AnyShapeStyle(palette.accent) : AnyShapeStyle(palette.ink.opacity(0.22)))
                            .frame(height: grown ? max(6, 190 * CGFloat(year.months[month]) / CGFloat(maxValue)) : 6)
                            .animation(reduceMotion ? nil : .spring(duration: 0.8, bounce: 0.3).delay(0.3 + 0.05 * Double(month)), value: grown)
                        Text(verbatim: symbols[month])
                            .font(.system(.caption2, design: .monospaced).weight(.bold))
                            .foregroundStyle(month == peak ? palette.ink : palette.secondaryInk)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 220, alignment: .bottom)
            .padding(.top, 12)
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
            VStack(alignment: .leading, spacing: 18) {
                WrappedEyebrow(text: wl("busiest day"), palette: palette).wrappedRise(0)
                Text(day.date.formatted(.dateTime.month(.abbreviated).day()))
                    .font(.system(size: 104, weight: .black).width(.compressed))
                    .minimumScaleFactor(0.4)
                    .lineLimit(1)
                    .foregroundStyle(palette.ink)
                    .wrappedRise(1)
                Text(day.date.formatted(.dateTime.weekday(.wide)))
                    .font(.system(.title2, design: .monospaced).weight(.bold))
                    .foregroundStyle(palette.accent)
                    .wrappedRise(2)
                Headline(text: wl("\(day.sessions.formatted()) agent sessions in a single day."), palette: palette).wrappedRise(3)
                if let weekday = year.busiestWeekday {
                    CardBody(text: wl("Across the year, \(Calendar.current.weekdaySymbols[weekday])s were your busiest."), palette: palette)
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
            VStack(alignment: .leading, spacing: 16) {
                WrappedEyebrow(text: wl("longest streak"), palette: palette).wrappedRise(0)
                WrappedCounter(value: streak.days, palette: palette, suffix: wl("days"))
                Headline(text: wl("in a row, \(streak.start.formatted(.dateTime.month(.abbreviated).day())) to \(streak.end.formatted(.dateTime.month(.abbreviated).day()))."), palette: palette)
                    .wrappedRise(2)
                CardBody(text: wl("You showed up on \(year.activeDays.formatted()) days this year."), palette: palette).wrappedRise(3)
                DayGrid(grid: year.dayGrid, palette: palette)
                    .padding(.top, 6)
                    .wrappedRise(4)
            }
        }
    }
}

/// The year as a contribution grid: a column per week, a cell per day.
private struct DayGrid: View {
    let grid: [Bool]
    let palette: WrappedPalette
    @State private var revealed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Canvas { context, size in
            let columns = Int(ceil(Double(grid.count) / 7))
            let gap: CGFloat = 2
            let cell = min((size.width - gap * CGFloat(columns - 1)) / CGFloat(columns), (size.height - gap * 6) / 7)
            for (index, active) in grid.enumerated() {
                let rect = CGRect(x: CGFloat(index / 7) * (cell + gap), y: CGFloat(index % 7) * (cell + gap), width: cell, height: cell)
                let color = active ? palette.accent : palette.ink.opacity(0.12)
                context.fill(Path(roundedRect: rect, cornerRadius: cell * 0.28), with: .color(color))
            }
        }
        .frame(height: 70)
        .mask(alignment: .leading) {
            GeometryReader { proxy in
                Rectangle().frame(width: revealed ? proxy.size.width : 0)
            }
        }
        .onAppear {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 1.4).delay(0.6)) { revealed = true }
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
            VStack(alignment: .leading, spacing: 18) {
                WrappedEyebrow(text: wl("your hour"), palette: palette).wrappedRise(0)
                HourDial(hours: year.hours, peak: peak, palette: palette)
                    .frame(maxWidth: 260, maxHeight: 260)
                    .frame(maxWidth: .infinity)
                    .wrappedRise(1)
                Text(wl("You're a \(persona.title)."))
                    .font(.system(.largeTitle).weight(.black).width(.condensed))
                    .foregroundStyle(palette.ink)
                    .wrappedRise(2)
                CardBody(text: wl("\(hourText(peak)) was when you started the most agents. \(persona.line)"), palette: palette)
                    .wrappedRise(3)
            }
        }
    }

    private func hourText(_ hour: Int) -> String {
        Calendar.current.date(from: DateComponents(hour: hour))?.formatted(.dateTime.hour()) ?? "\(hour):00"
    }
}

/// A 24-hour dial: a petal per hour, sized by sessions started then, and a hand on the peak.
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
            let inner = radius * 0.28
            context.stroke(Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)),
                           with: .color(palette.ink.opacity(0.15)), lineWidth: 1)
            for hour in 0..<24 {
                let angle = (Double(hour) / 24) * 2 * .pi - .pi / 2
                let length = (radius - inner) * (0.08 + 0.92 * Double(hours[hour]) / maxValue)
                var path = Path()
                path.move(to: CGPoint(x: center.x + inner * cos(angle), y: center.y + inner * sin(angle)))
                path.addLine(to: CGPoint(x: center.x + (inner + length) * cos(angle), y: center.y + (inner + length) * sin(angle)))
                context.stroke(path, with: .color(hour == peak ? palette.accent : palette.ink.opacity(0.35)),
                               style: StrokeStyle(lineWidth: hour == peak ? 9 : 6, lineCap: .round))
            }
            context.fill(Path(ellipseIn: CGRect(x: center.x - 5, y: center.y - 5, width: 10, height: 10)), with: .color(palette.ink))
        }
        .aspectRatio(1, contentMode: .fit)
        // A Canvas draws its last state, never the frames between: the dial grows and turns into place as a whole.
        .scaleEffect(0.35 + 0.65 * progress)
        .rotationEffect(.degrees(-120 * (1 - progress)))
        .opacity(0.3 + 0.7 * progress)
        .onAppear {
            if reduceMotion {
                progress = 1
            } else {
                withAnimation(.spring(duration: 1.2, bounce: 0.25).delay(0.3)) { progress = 1 }
            }
        }
        .accessibilityHidden(true)
    }
}

private struct RankCard: View {
    enum Unit { case sessions, share }

    let eyebrow: String
    let headline: String
    let ranks: [WrappedRank]
    let unit: Unit
    let palette: WrappedPalette
    let mono: Bool
    @State private var filled = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let top = Double(max(1, ranks.first?.count ?? 1))
        VStack(alignment: .leading, spacing: 18) {
            WrappedEyebrow(text: eyebrow, palette: palette).wrappedRise(0)
            Headline(text: headline, palette: palette).wrappedRise(1)
            VStack(alignment: .leading, spacing: 14) {
                ForEach(Array(ranks.enumerated()), id: \.element.id) { index, rank in
                    VStack(alignment: .leading, spacing: 6) {
                        AnyLayout(typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
                                  : AnyLayout(HStackLayout(alignment: .firstTextBaseline))) {
                            Text(verbatim: "\(index + 1)")
                                .font(.system(.title3, design: .monospaced).weight(.black))
                                .foregroundStyle(index == 0 ? palette.accent : palette.secondaryInk)
                                .frame(minWidth: 22, alignment: .leading)
                            Text(verbatim: rank.name)
                                .font(mono ? .system(.title3, design: .monospaced).weight(.bold) : .title3.weight(.bold))
                                .foregroundStyle(palette.ink)
                                .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                                .truncationMode(.middle)
                            if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
                            Text(unit == .share ? rank.share.formatted(.percent.precision(.fractionLength(0))) : rank.count.formatted())
                                .font(.headline.monospacedDigit())
                                .foregroundStyle(palette.secondaryInk)
                        }
                        GeometryReader { proxy in
                            Capsule()
                                .fill(index == 0 ? palette.accent : palette.ink.opacity(0.3))
                                .frame(width: filled ? max(8, proxy.size.width * Double(rank.count) / top) : 8)
                                .animation(reduceMotion ? nil : .spring(duration: 0.9, bounce: 0.2).delay(0.35 + 0.1 * Double(index)), value: filled)
                        }
                        .frame(height: 6)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: "\(index + 1). \(rank.name)"))
                    .accessibilityValue(Text(unit == .share ? rank.share.formatted(.percent.precision(.fractionLength(0)))
                                             : wl("\(rank.count) sessions")))
                    .wrappedRise(2 + index)
                }
            }
        }
        .onAppear { filled = true }
    }
}

private struct PullRequestsCard: View {
    let year: WrappedYear
    let palette: WrappedPalette

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            WrappedEyebrow(text: wl("gh pr create"), palette: palette).wrappedRise(0)
            WrappedCounter(value: year.pullRequests, palette: palette)
            Headline(text: year.pullRequests == 1 ? wl("pull request opened from your agent sessions.")
                     : wl("pull requests opened from your agent sessions."), palette: palette)
                .wrappedRise(2)
            if let repo = year.topPullRequestRepo {
                CardBody(text: wl("Most of them went to \(repo.name)."), palette: palette).wrappedRise(3)
            }
        }
    }
}

private struct FirstChatCard: View {
    let year: WrappedYear
    let palette: WrappedPalette

    var body: some View {
        if let first = year.firstChat {
            VStack(alignment: .leading, spacing: 20) {
                WrappedEyebrow(text: wl("where it started"), palette: palette).wrappedRise(0)
                Headline(text: wl("Your first agent of the year, on \(first.date.formatted(.dateTime.month(.wide).day())):"), palette: palette)
                    .wrappedRise(1)
                VStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: "“\(first.title)”")
                        .font(.system(.title, design: .serif).weight(.semibold).italic())
                        .foregroundStyle(palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: "— \(first.harness)")
                        .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                        .foregroundStyle(palette.accent)
                }
                .padding(22)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                .rotationEffect(.degrees(-1.5))
                .wrappedRise(2)
                CardBody(text: wl("\(year.allSessions.formatted()) sessions later, here you are."), palette: palette).wrappedRise(3)
            }
        }
    }
}

private struct SetupCard: View {
    let year: WrappedYear
    let palette: WrappedPalette

    var body: some View {
        let snapshot = year.snapshot
        let items: [(String, Int, String)] = [
            ("desktopcomputer", snapshot.macs, snapshot.macs == 1 ? wl("Mac") : wl("Macs")),
            ("square.stack.3d.up", snapshot.workspaces, snapshot.workspaces == 1 ? wl("workspace") : wl("workspaces")),
            ("terminal", snapshot.terminals, snapshot.terminals == 1 ? wl("terminal") : wl("terminals")),
            ("sparkles", snapshot.agentTabs, snapshot.agentTabs == 1 ? wl("agent tab") : wl("agent tabs")),
            ("safari", snapshot.browsers, snapshot.browsers == 1 ? wl("browser tab") : wl("browser tabs")),
        ].filter { $0.1 > 0 }
        VStack(alignment: .leading, spacing: 18) {
            WrappedEyebrow(text: wl("right now"), palette: palette).wrappedRise(0)
            Headline(text: wl("Your setup, as you leave \(String(year.year))."), palette: palette).wrappedRise(1)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 140, maximum: 260), spacing: 12)], alignment: .leading, spacing: 12) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    VStack(alignment: .leading, spacing: 4) {
                        Image(systemName: item.0)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(palette.accent)
                        WrappedCounter(value: item.1, palette: palette, size: 52)
                        Text(item.2)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.secondaryInk)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .accessibilityElement(children: .combine)
                    .wrappedRise(2 + index)
                }
            }
        }
    }
}
#endif
