#if os(iOS) && DEBUG
import CmuxSpinner
import SwiftUI

// Token pages: overview, colour, type, spacing/radii/glass, motion and haptics, icons.

/// A sample screen in the direction: a Chiefs list under a toolbar, with the composer docked.
struct CatalogOverview: View {
    let t: CatalogTokens

    var body: some View {
        CatalogGroup(id: "screen", title: "A screen in this direction", note: "Chiefs list, toolbar circles, status marks, composer", t: t) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    CatCircle(symbol: "line.3.horizontal", look: .normal, t: t)
                    Spacer()
                    CatCircle(symbol: "square.and.pencil", look: .normal, t: t)
                }
                Text(verbatim: "Chiefs").catalogType(.largeTitle, t.direction).foregroundStyle(t.label)
                Text(verbatim: "Pinned").catalogType(.sectionHeader, t.direction).foregroundStyle(t.label2)
                CatList(t: t) {
                    CatRow(title: "Release checklist", subtitle: "Approve: push tag v0.94.0?", meta: "2m", unread: true, t: t) {
                        CatAvatar(initials: "RC", hue: CatalogColors.team[1].1, t: t)
                    } trailing: { CatStatusMark(state: .needsInput, t: t) }
                    CatRow(title: "Design system", subtitle: "Writing tokens.json…", meta: "now", t: t) {
                        CatAvatar(initials: "DS", hue: CatalogColors.team[8].1, t: t)
                    } trailing: { CatStatusMark(state: .running, t: t) }
                    CatRow(title: "Flaky test triage", subtitle: "Found the race in LinkRecoveryTests.", meta: "1h", t: t) {
                        CatAvatar(initials: "FT", hue: CatalogColors.team[4].1, t: t)
                    } trailing: { EmptyView() }
                    CatRow(title: "Billing webhook", subtitle: "Stripe returned 500 three times.", meta: "3h", t: t) {
                        CatAvatar(initials: "BW", hue: CatalogColors.team[0].1, t: t)
                    } trailing: { CatStatusMark(state: .error, t: t) }
                }
                CatComposer(look: .typing, t: t)
            }
        }
    }
}

struct CatalogColorPage: View {
    let t: CatalogTokens
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ForEach(CatalogColors.groups(t.direction), id: \.id) { group in
            CatalogGroup(id: group.id, title: group.title,
                         note: group.id == "text" || group.id == "fills" ? "Increase Contrast raises separator, cardStroke, label2, label3 and legal" : nil,
                         t: t) {
                VStack(spacing: 8) {
                    ForEach(group.entries) { entry in swatchRow(entry) }
                }
            }
            if group.id == "status" { agentGroup }
        }
        CatalogGroup(id: "team", title: "Team colours", note: "The only saturated hues in chrome", t: t) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 8)], spacing: 8) {
                ForEach(CatalogColors.team, id: \.0) { name, color in
                    VStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 10, style: .continuous).fill(t.color(color)).frame(height: 40)
                        Text(verbatim: name).font(.caption).foregroundStyle(t.label)
                        Text(verbatim: catalogHex(t.rgba(color))).font(.caption2.monospaced()).foregroundStyle(t.label2)
                    }
                }
            }
        }
        CatalogGroup(id: "terminal", title: "Terminal palette", note: "The Mac's default, used before the Mac sends its theme. Chrome never takes it.", t: t) {
            let palette = t.dark ? CatalogColors.terminalDark : CatalogColors.terminalLight
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: "~/cmux $ git status\nOn branch feat-cmux-next")
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(Color(catalogRGBA: palette.fg))
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(catalogRGBA: palette.bg), in: RoundedRectangle(cornerRadius: t.radiusCodeBox, style: .continuous))
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 30), spacing: 4)], spacing: 4) {
                    ForEach(Array(palette.ansi.enumerated()), id: \.offset) { index, value in // visible-only: a fixed catalog sample of at most 30 items
                        VStack(spacing: 2) {
                            RoundedRectangle(cornerRadius: 4).fill(Color(catalogRGBA: value)).frame(height: 28)
                                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(t.cardStroke, lineWidth: 0.5))
                            Text(verbatim: "\(index)").font(.caption2.monospaced()).foregroundStyle(t.label2)
                        }
                    }
                }
            }
        }
    }

    private var agentGroup: some View {
        CatalogGroup(id: "agent", title: "Agent state", note: t.isB ? "B: needs-you and error are solid chips" : "A: a dot; needs-you is the one state that speaks", t: t) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(CatAgentState.allCases, id: \.self) { state in
                    HStack(spacing: 12) {
                        CatStatusMark(state: state, t: t).frame(minWidth: 90, alignment: .leading)
                        Text(verbatim: "agent.\(state.rawValue)").font(.footnote.monospaced()).foregroundStyle(t.label)
                        Spacer()
                    }
                }
            }
        }
    }

    private func swatchRow(_ entry: ColorTokenEntry) -> some View {
        // At accessibility sizes the swatch, the name and the value stack (§3.2).
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            ZStack {
                // A checkerboard shows translucency.
                Canvas { context, size in
                    let cell: CGFloat = 6
                    for x in stride(from: 0, to: size.width, by: cell) {
                        for y in stride(from: 0, to: size.height, by: cell) where (Int(x / cell) + Int(y / cell)).isMultiple(of: 2) {
                            context.fill(Path(CGRect(x: x, y: y, width: cell, height: cell)), with: .color(.gray.opacity(0.35)))
                        }
                    }
                }
                t.color(entry.color)
            }
            .frame(width: 44, height: 32)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(t.cardStroke, lineWidth: 0.5))
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(verbatim: entry.name).font(.system(.subheadline, weight: .medium)).foregroundStyle(t.label)
                    if entry.color.hasHighContrast && t.highContrast {
                        Text(verbatim: "HC").font(.caption2.weight(.bold)).foregroundStyle(t.onAccent)
                            .padding(.horizontal, 4).background(t.accent, in: Capsule())
                    }
                }
                if !entry.note.isEmpty {
                    Text(verbatim: entry.note).font(.caption).foregroundStyle(t.label2).lineLimit(2)
                }
            }
            if !typeSize.isAccessibilitySize { Spacer(minLength: 4) }
            Text(verbatim: catalogHex(t.rgba(entry.color))).font(.caption.monospaced()).foregroundStyle(t.label2)
        }
    }
}

struct CatalogTypePage: View {
    let t: CatalogTokens
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let groups: [(String, String, [CatalogTypeRole])] = [
            ("titles", "Titles", [.largeTitle, .heroTitle, .welcomeTitle, .sidebarTitle, .sheetTitle, .screenTitle]),
            ("text", "Text", [.body, .rowTitle, .rowSubtitle, .chip, .toolRow, .meta, .sectionHeader, .badge, .legal]),
            ("mono", "Mono (terminal strings only)", [.code, .codeLabel, .diffGutter, .codeDigit]),
        ]
        ForEach(groups, id: \.0) { id, title, roles in
            CatalogGroup(id: id, title: title, note: "Dynamic Type: \(String(describing: size))", t: t) {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(roles) { role in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: role.sample).catalogType(role, t.direction).foregroundStyle(t.label)
                            Text(verbatim: "\(role.rawValue) · \(role.spec)\(role.bChange.map { " · " + $0 } ?? "")")
                                .font(.caption2.monospaced())
                                .foregroundStyle(role.bChange != nil && t.isB ? t.needsYou : t.label3)
                        }
                    }
                }
            }
        }
        CatalogGroup(id: "rules", title: "Rules", t: t) {
            VStack(alignment: .leading, spacing: 8) {
                rule("SF Pro and SF Mono, nothing bundled, never a serif")
                rule("Every role is a text style: xSmall to AX5")
                rule("Mono only for strings from a terminal; counts use monospaced digits")
                rule("At AX sizes rows stack instead of sitting side by side")
            }
        }
    }

    private func rule(_ text: String) -> some View {
        Label { Text(verbatim: text).font(.subheadline).foregroundStyle(t.label) } icon: {
            Image(systemName: "checkmark").foregroundStyle(t.label2)
        }
    }
}

struct CatalogLayoutPage: View {
    let t: CatalogTokens

    var body: some View {
        CatalogGroup(id: "spacing", title: "Spacing", note: "4 pt grid, one 2 pt half step; 1-6 equal the Mac's --ds-space", t: t) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach([("half", 2), ("1", 4), ("2", 8), ("3", 12), ("4", 16), ("margin", 20), ("5", 24), ("6", 32), ("7", 48)], id: \.0) { name, value in
                    StateRow(alignment: .center, spacing: 12) {
                        Text(verbatim: "space.\(name)").font(.footnote.monospaced()).foregroundStyle(t.label).catalogLabelColumn(110)
                        Rectangle().fill(name == "margin" ? t.needsYou : t.label2).frame(width: CGFloat(value) * 3, height: 14)
                        Text(verbatim: "\(value)").font(.footnote.monospacedDigit()).foregroundStyle(t.label2)
                    }
                }
            }
        }
        CatalogGroup(id: "radii", title: "Radii", note: t.isB ? "B: the Mac's radii: card 12, composer 12, input 8, rect buttons 8" : "Continuous corners; nested shapes concentric", t: t) {
            StateGrid(minimum: 96) {
                ForEach([("xs", t.radiusXS), ("tag", t.radiusTag), ("press", t.radiusPress), ("avatar", t.radiusAvatar),
                         ("codeBox", t.radiusCodeBox), ("input", t.radiusInput), ("card", t.radiusCard),
                         ("composer", t.radiusComposer), ("group", t.radiusGroup)], id: \.0) { name, radius in
                    StateCell(state: "\(name) \(Int(radius))", t: t) {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .fill(t.surface)
                            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(t.label2, lineWidth: 1))
                            .frame(width: 80, height: 56)
                    }
                }
                StateCell(state: "capsule", t: t) {
                    Capsule().fill(t.surface).overlay(Capsule().strokeBorder(t.label2, lineWidth: 1)).frame(width: 80, height: 36)
                }
                StateCell(state: "concentric", t: t) {
                    RoundedRectangle(cornerRadius: t.radiusCard, style: .continuous).fill(t.surface)
                        .frame(width: 80, height: 56)
                        .overlay {
                            RoundedRectangle(cornerRadius: t.radiusCard - 6, style: .continuous).strokeBorder(t.label2, lineWidth: 1).padding(6)
                        }
                }
            }
        }
        CatalogGroup(id: "elevation", title: "Elevation", note: "Depth comes from glass; shadows only for content that lifts", t: t) {
            StateRow(spacing: 16) {
                ForEach([("elevation.1", 2.0, 1.0, 0.12), ("elevation.2", 6.0, 2.0, 0.16), ("lift", 24.0, 8.0, 0.30)], id: \.0) { name, blur, y, alpha in
                    StateCell(state: name, t: t) {
                        RoundedRectangle(cornerRadius: t.radiusCodeBox, style: .continuous).fill(t.card)
                            .frame(width: 88, height: 64)
                            .shadow(color: .black.opacity(alpha), radius: blur / 2, y: y)
                    }
                }
            }
            .padding(.vertical, 8)
        }
        CatalogGroup(id: "glass", title: "Glass", note: t.isB ? "B: opaque ink chrome; glass only where the OS forces it" : "Glass is the navigation layer only; never glass on glass", t: t) {
            VStack(alignment: .leading, spacing: 12) {
                StateRow(alignment: .center, spacing: 14) {
                    StateCell(state: "glass.control", t: t, alignment: .center) { CatCircle(symbol: "arrow.down", look: .normal, t: t) }
                    StateCell(state: "glass.notice", t: t, alignment: .center) {
                        Text(verbatim: "Reconnecting…").font(.footnote.weight(.medium)).foregroundStyle(t.label)
                            .padding(.horizontal, 12).frame(minHeight: 32)
                            .catalogGlass(t.isB ? AnyInsettable.rect(8) : AnyInsettable.capsule, t)
                    }
                    StateCell(state: "composer", t: t, alignment: .center) {
                        Text(verbatim: "Message").font(.footnote).foregroundStyle(t.label3)
                            .frame(minWidth: 90, minHeight: 40)
                            .catalogGlass(AnyInsettable.rect(t.radiusComposer / 2), t)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, minHeight: 120)
                .background(CatalogBackdrop(t: t).clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous)))
                Text(verbatim: "Reduce Transparency: our glass becomes surface + cardStroke. Increase Contrast: a 1 pt cardStroke rim.")
                    .font(.caption).foregroundStyle(t.label2)
            }
        }
    }
}

struct CatalogMotionPage: View {
    let t: CatalogTokens
    @State private var played = false

    var body: some View {
        CatalogGroup(id: "durations", title: "Durations", note: "The Mac's motion scale, so a fold takes the same time on both", t: t) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach([("quick", 80, "Pressed fills, leaving"), ("micro", 120, "Chip, popover"),
                         ("standard", 180, "Row moves, folds"), ("large", 240, "The ceiling")], id: \.0) { name, ms, use in
                    StateRow(alignment: .center, spacing: 10) {
                        Text(verbatim: name).font(.footnote.monospaced()).foregroundStyle(t.label).catalogLabelColumn(74)
                        Capsule().fill(t.label2).frame(width: CGFloat(ms) * 0.7, height: 10)
                        Text(verbatim: "\(ms) ms · \(use)").font(.caption).foregroundStyle(t.label2)
                    }
                }
            }
        }
        CatalogGroup(id: "springs", title: "Springs", note: "Bounce 0 for anything the app moves by itself; tap to play", t: t) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach([("snap", 0.18, 0.0), ("smooth", 0.24, 0.0), ("arrive", 0.24, 0.0), ("screen", 0.24, 0.0),
                         ("drawer", 0.42, 0.0), ("springBack", 0.30, 0.15)], id: \.0) { name, duration, bounce in
                    StateRow(alignment: .center, spacing: 10) {
                        Text(verbatim: name).font(.footnote.monospaced()).foregroundStyle(t.label).catalogLabelColumn(90)
                        GeometryReader { proxy in
                            Circle().fill(t.accent).frame(width: 14, height: 14)
                                .offset(x: played ? proxy.size.width - 14 : 0)
                                .animation(.spring(duration: duration, bounce: bounce), value: played)
                        }
                        .frame(height: 14)
                        Text(verbatim: "\(Int(duration * 1000)) ms\(bounce > 0 ? ", 0.15" : "")").font(.caption.monospacedDigit()).foregroundStyle(t.label2)
                    }
                }
                CatButton(kind: .secondary, height: 40, state: .normal, title: "Play", symbol: "play.fill", t: t)
                    .onTapGesture { played.toggle() }
                Text(verbatim: "sendPop 450 ms (.34, 1.3, .64, 1) from 0.92 · spinner 2 s · shimmer 1.6 s · skeleton after 250 ms · toast 3 s")
                    .font(.caption).foregroundStyle(t.label2)
            }
        }
        CatalogGroup(id: "haptics", title: "Haptics and sound", note: "Gated by Settings › Haptic feedback and Low Power Mode. Sound: none.", t: t) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach([("Send, submit, approve", "impact light"), ("Stream starts", "selection, once a turn"),
                         ("Ask arrives", "warning"), ("Error", "error"), ("Pairing, sign-in", "success"),
                         ("Team switch, chip, picker", "selection"), ("Threshold crossed", "impact light 0.5"),
                         ("Copy", "impact light 0.7"), ("Terminal key bar", "impact light 0.5")], id: \.0) { event, feedback in
                    StateRow(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: event).font(.subheadline).foregroundStyle(t.label)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(verbatim: feedback).font(.footnote.monospaced()).foregroundStyle(t.label2)
                    }
                }
            }
        }
    }
}

struct CatalogIconsPage: View {
    let t: CatalogTokens

    static let symbols = ["chevron.left", "xmark", "plus", "square.and.pencil", "line.3.horizontal", "magnifyingglass",
                          "gearshape", "bubble.left.and.bubble.right", "square.grid.2x2", "terminal", "arrow.up", "stop.fill",
                          "mic", "paperclip", "doc.on.doc", "checkmark", "ellipsis", "arrow.down", "bell", "person.crop.circle",
                          "desktopcomputer", "wifi.slash", "exclamationmark.triangle", "arrow.clockwise", "trash", "pin",
                          "keyboard", "globe", "folder", "sparkles"]

    var body: some View {
        CatalogGroup(id: "symbols", title: "SF Symbols in use", note: "Monochrome in label; filled only when selected", t: t) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 8)], spacing: 12) {
                ForEach(Self.symbols, id: \.self) { name in // visible-only: a fixed catalog sample of at most 30 items
                    VStack(spacing: 4) {
                        Image(systemName: name).font(.system(.body)).foregroundStyle(t.label).frame(height: 24)
                        Text(verbatim: name).font(.system(size: 9).monospaced()).foregroundStyle(t.label3).lineLimit(1) // design-literal: catalog caption
                    }
                }
            }
        }
        CatalogGroup(id: "rules", title: "Selected and toggled", t: t) {
            StateRow(spacing: 24) {
                ForEach([("bubble.left.and.bubble.right", "Chiefs"), ("square.grid.2x2", "Workspaces"), ("gearshape", "Settings")], id: \.0) { symbol, title in
                    StateCell(state: title, t: t, alignment: .center) {
                        HStack(spacing: 10) {
                            Image(systemName: symbol).foregroundStyle(t.label2)
                            Image(systemName: symbol + ".fill").foregroundStyle(t.label)
                        }
                        .font(.title3)
                    }
                }
            }
        }
    }
}
#endif
