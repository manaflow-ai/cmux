import SwiftUI

/// Colors: every palette token with its value in the current appearance, then the colors that
/// belong to one feature, the team colors and the brand mark's ramp.
struct CatalogColors: View {
    private static let workspaceSwatchNames = ["grey", "blue", "red", "yellow", "green", "pink", "purple", "cyan", "orange"]

    var body: some View {
        CatalogSection("Colors", note: "Chrome is neutral: true black and white, and the accent is the foreground color. The only hues are status, teams and code.") {
            ForEach(Palette.groups, id: \.title) { group in
                CatalogGroup(group.title) { CatalogSwatchGrid(tokens: group.tokens) }
            }
            CatalogGroup("Teams", source: "Palette.teamChoices") {
                CatalogSwatchGrid(tokens: Palette.teamChoices.map { (name: $0.name, token: $0.token) })
            }
            CatalogGroup("Chiefs list", source: "ChiefsPalette") {
                CatalogSwatchGrid(tokens: [
                    ("monogramTop", ChiefsPalette.monogramTop), ("monogramBottom", ChiefsPalette.monogramBottom),
                    ("monogramInk", ChiefsPalette.monogramInk), ("swipeRead", ChiefsPalette.swipeRead),
                    ("swipePin", ChiefsPalette.swipePin), ("swipeAlerts", ChiefsPalette.swipeAlerts),
                ])
            }
            CatalogGroup("Chief conversation", source: "ChatTokens") {
                CatalogSwatchGrid(tokens: [
                    ("chatIncomingBubble", Palette.chatIncomingBubble),
                    ("chatQuickActionFill", Palette.chatQuickActionFill),
                    ("chatFailureMark", Palette.chatFailureMark),
                ])
            }
            CatalogGroup("Workspace tabs", source: "WorkspaceTabsTokens") {
                CatalogSwatchGrid(tokens: [
                    ("tabGridTop", Palette.tabGridTop), ("tabGridBottom", Palette.tabGridBottom),
                    ("tabsAccent", Palette.tabsAccent), ("onTabGroup", Palette.onTabGroup),
                ])
            }
            CatalogGroup("Workspace swatches", source: "WorkspaceSwatch") { workspaceSwatches }
            CatalogGroup("Brand mark", source: "BrandMark") { brandMark }
        }
    }

    private var workspaceSwatches: some View {
        LazyVGrid(columns: CatalogFormat.columns(minimum: 96), alignment: .leading, spacing: Spacing.m) {
            ForEach(Self.workspaceSwatchNames, id: \.self) { name in
                HStack(spacing: Spacing.s) {
                    Circle()
                        .fill(WorkspaceSwatch.color(named: name) ?? Palette.fill.color)
                        .frame(width: 20, height: 20)
                    Text(verbatim: name).font(Typeface.meta.weight(.medium)).foregroundStyle(Palette.label)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private var brandMark: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            CatalogSpecimen("ramp: 17 stops, the chevron's left edge to its tip") {
                LinearGradient(stops: BrandMark.ramp, startPoint: .leading, endPoint: .trailing)
                    .frame(height: 24)
                    .clipShape(.rect(cornerRadius: Radius.tag, style: .continuous))
            }
            CatalogSwatchGrid(tokens: [
                ("gradient 0", ColorToken(BrandMark.gradientValues[0])),
                ("gradient 1", ColorToken(BrandMark.gradientValues[1])),
                ("gradient 2", ColorToken(BrandMark.gradientValues[2])),
            ])
        }
    }
}

/// Type: every role set in its own font, with its name and what it is for.
struct CatalogType: View {
    var body: some View {
        CatalogSection("Type", note: "SF Pro through Dynamic Type text styles only. A feature picks a role, never a size.") {
            CatalogGroup("Roles") {
                ForEach(Typeface.all, id: \.name) { role in
                    specimen(role.name, font: role.font, use: role.use)
                }
            }
            CatalogGroup("Body line spacing") {
                CatalogSpecimen("body + bodyLineSpacing \(CatalogFormat.points(Typeface.bodyLineSpacing)): a 28 pt pitch at the default size") {
                    Text("Prose sets in body with six points of extra line spacing, so a long answer from an agent reads as paragraphs and not as a wall.")
                        .font(Typeface.body)
                        .lineSpacing(Typeface.bodyLineSpacing)
                        .foregroundStyle(Palette.label)
                }
            }
            CatalogGroup("Chiefs list", source: "ChiefsTypeface") {
                specimen("chevron", font: ChiefsTypeface.chevron, use: "Row chevron")
                specimen("tileDetail", font: ChiefsTypeface.tileDetail, use: "Pinned tile detail")
                specimen("emptyNote", font: ChiefsTypeface.emptyNote, use: "Empty list note")
                specimen("listAction", font: ChiefsTypeface.listAction, use: "List action")
            }
            CatalogGroup("Chief conversation", source: "ChatTokens") {
                specimen("chatStatus", font: Typeface.chatStatus, use: "Status under a streaming reply")
                specimen("chatStepTitle", font: Typeface.chatStepTitle, use: "A step's title")
                specimen("chatDisclosure", font: Typeface.chatDisclosure, use: "Details chevron")
            }
        }
    }

    private func specimen(_ name: String, font: Font, use: String) -> some View {
        CatalogSpecimen("\(name) · \(use)") {
            Text("Agents at work 0123").font(font).foregroundStyle(Palette.label).lineLimit(1)
        }
    }
}

/// Metrics: the spacing scale, the radii, the fixed sizes and the list column math.
struct CatalogMetrics: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        CatalogSection("Metrics", note: "A 4 pt grid, with xxs and three half steps (tight, snug, roomy) between its steps. Every rounded shape is continuous.") {
            CatalogGroup("Spacing") {
                ForEach(Spacing.all, id: \.name) { step in
                    HStack(spacing: Spacing.m) {
                        Text(verbatim: step.name).font(Typeface.code).foregroundStyle(Palette.label)
                            .frame(width: 52, alignment: .leading)
                        Text(verbatim: CatalogFormat.points(step.value)).font(Typeface.code).foregroundStyle(Palette.label2)
                            .frame(width: 28, alignment: .trailing)
                        Rectangle().fill(Palette.label).frame(width: step.value, height: 12)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            CatalogGroup("Radius") {
                LazyVGrid(columns: CatalogFormat.columns(minimum: 96), alignment: .leading, spacing: Spacing.l) {
                    ForEach(Radius.all, id: \.name) { radius in
                        CatalogSpecimen("\(radius.name) \(CatalogFormat.points(radius.value))") {
                            RoundedRectangle(cornerRadius: radius.value, style: .continuous)
                                .fill(Palette.surfaceRaised)
                                .frame(width: 88, height: 88)
                        }
                    }
                }
            }
            CatalogGroup("Sizing") {
                ForEach(Sizing.all, id: \.name) { size in
                    CatalogValueRow(size.name, CatalogFormat.points(size.value))
                }
                CatalogValueRow("macDotLimit", "\(Sizing.macDotLimit)")
                CatalogValueRow("sidebarWidth(402)", CatalogFormat.points(Sizing.sidebarWidth(forScreenWidth: 402)))
            }
            CatalogGroup("List column", source: "at this text size") {
                column("plain", ListColumn.plain(dynamicTypeSize))
                column("grouped", ListColumn.grouped(dynamicTypeSize))
                column("conversation", ListColumn.conversation(dynamicTypeSize))
                CatalogValueRow("avatar", CatalogFormat.points(ListColumn.avatar(dynamicTypeSize)))
            }
            CatalogGroup("List row") {
                CatalogValueRow("insets (top, leading, bottom, trailing)", insets(ListRowMetrics.insets))
                CatalogValueRow("headerInsets", insets(ListRowMetrics.headerInsets))
                CatalogValueRow("lineSpacing", CatalogFormat.points(ListRowMetrics.lineSpacing))
                CatalogValueRow("minHeight", CatalogFormat.points(ListRowMetrics.minHeight))
                CatalogValueRow("compactMinHeight", CatalogFormat.points(ListRowMetrics.compactMinHeight))
                CatalogValueRow("separatorTrailing", CatalogFormat.points(ListRowMetrics.separatorTrailing))
            }
            CatalogGroup("Dimming", source: "a control or row that cannot be used fades whole") {
                ForEach(Dimming.all, id: \.name) { step in
                    CatalogSpecimen("\(step.name) \(CatalogFormat.points(step.value))") {
                        CapsuleButton("Continue", size: .inline) {}.allowsHitTesting(false).opacity(step.value)
                    }
                }
            }
            CatalogGroup("Welcome and sign-in", source: "WelcomeSizing") {
                ForEach(WelcomeSizing.all, id: \.name) { size in
                    CatalogValueRow(size.name, CatalogFormat.points(size.value))
                }
            }
            CatalogGroup("Chiefs list", source: "ChiefsSizing") {
                CatalogValueRow("gutter", CatalogFormat.points(ChiefsSizing.gutter))
                CatalogValueRow("avatarGap", CatalogFormat.points(ChiefsSizing.avatarGap))
                CatalogValueRow("avatarMax", CatalogFormat.points(ChiefsSizing.avatarMax))
                CatalogValueRow("tileAvatar", CatalogFormat.points(ChiefsSizing.tileAvatar))
                CatalogValueRow("tileDot", CatalogFormat.points(ChiefsSizing.tileDot))
                CatalogValueRow("rowPadding", CatalogFormat.points(ChiefsSizing.rowPadding))
            }
        }
    }

    private func column(_ name: String, _ column: ListColumn) -> some View {
        CatalogValueRow(
            name,
            "mark \(CatalogFormat.points(column.mark)) + gap \(CatalogFormat.points(column.gap)) = text \(CatalogFormat.points(column.text))"
        )
    }

    private func insets(_ insets: EdgeInsets) -> String {
        [insets.top, insets.leading, insets.bottom, insets.trailing].map(CatalogFormat.points).joined(separator: ", ")
    }
}
