# The design system

`CmuxDesignSystem` is the one place the cmux iPhone app's look lives: its colors, type, spacing,
radii, sizes, motion and haptics (the tokens), and the shared views built from them (the
components). It has no dependencies. Every other module of `cmux-ios/Modules` draws with it, and
none of them holds a color, a font size or a spring of its own.

Its values are the current app's (`cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileDesign`), carried
over one for one. The table at the end names the file each family came from.

Source: `cmux-ios/Modules/Sources/CmuxDesignSystem`. Tests: `cmux-ios/Modules/Tests/CmuxDesignSystemTests`.

## Parts

```mermaid
flowchart TD
    subgraph Tokens
        Palette["Palette + ColorToken<br/>colors: dark, light, Increase Contrast"]
        Typeface["Typeface<br/>type roles"]
        Metrics["Spacing, Radius, Sizing<br/>ListColumn, ListRowMetrics"]
        Motion["Motion + Spring<br/>springs, loops, shake"]
        Haptics["Haptics + LowPowerMode"]
        Area["Per-feature tokens<br/>ChiefsPalette, ChatTokens,<br/>WorkspaceTabsTokens, BrandMark"]
    end

    subgraph Components
        Buttons["CapsuleButton, GlassCircleButton,<br/>FloatingActionButton, Chip,<br/>IconAction, RetryButton, PressFillStyle"]
        Marks["CmuxMark, Wordmark, StatusDot,<br/>Avatar, TeamAvatar, Spinner"]
        Rows["GutterRow, RowText, ListSectionHeader,<br/>ListSeparator, SettingsLabel, SettingsValueRow,<br/>TeamRow, StatusBanner, Toast"]
        States["EmptyStateView, FailureCard,<br/>SkeletonRow, SkeletonList, Shimmer"]
        Inputs["CodeBoxes, input and glass surfaces"]
    end

    Catalog["DesignCatalog<br/>every token and component, every state"]

    Tokens --> Components
    Tokens --> Catalog
    Components --> Catalog

    Components --> PagedList["CmuxPagedList"]
    Components --> FeatureKit["CmuxFeatureKit"]
    Components --> Session["CmuxSessionFeature"]
    Components --> Chiefs["CmuxChiefsFeature"]
    Components --> Workspaces["CmuxWorkspacesFeature"]
    Components --> Settings["CmuxSettingsFeature"]
    Components --> Shell["CmuxAppShell"]
    Catalog --> Settings
```

Tokens know nothing about components. Components read only tokens. The catalog reads both and is
read by Settings, which shows it in DEBUG builds.

## Rules

1. **The accent is neutral.** `Palette.accent` is the foreground color: white in dark, black in
   light. Primary buttons, the selected tab and the send circle take it. There is no blue in
   chrome and no accent picker. The only hues are status (green, red, yellow, orange), a team's
   own color, the colors of code, and the brand mark's own gradient.
2. **Glass only on the navigation layer.** Liquid Glass is for what floats over content: toolbar
   items (the system draws theirs), `GlassCircleButton`, `FloatingActionButton`, the secondary
   capsule, banners, toasts and the composer card. Rows, cards and grounds are opaque.
3. **One text column per list.** A row's marks (dots, chevrons, icons, small avatars, spinners)
   hang in a leading gutter, and every title, header and separator in that list starts at one x:
   `ListColumn.text`. A row is a `GutterRow`; the gutter keeps its width whether or not the row
   has a mark. Plain lists use `ListColumn.plain` (a 32 pt gutter), settings lists
   `ListColumn.grouped` (a 22 pt icon column and 14 pt), conversation lists
   `ListColumn.conversation` (a 26 pt gutter, the avatar and 12 pt). All three grow with the
   person's text size. Grouped lists keep the system's own section headers.
4. **A 4 pt grid.** `Spacing` steps are multiples of four, with `xxs` (2) and three half steps
   between them: `tight` (6), `snug` (10), `roomy` (14). Every rounded shape is continuous and
   takes its radius from `Radius`. A control or row that cannot be used fades whole, by a
   `Dimming` value; its colors never change.
5. **A color is a token.** A view takes `Palette.label2`, never a literal. A token carries its
   dark and light values and, where it has them, its Increase Contrast values, and resolves from
   the view's own environment.
6. **A font is a role.** `Typeface` roles are Dynamic Type text styles, so all text scales. A
   fixed point size is only for a glyph sized to its container (an avatar's initial).
7. **Motion is a token.** A view animates with a `Motion` spring through `.motion(_:value:)`.
   Under Reduce Motion a move becomes the `snap` crossfade, the shimmer stops and the spinner
   holds still. A change that only fades or recolors (a selection, a stroke) takes
   `.animation(Motion.snap.animation.unlessReduceMotion, value:)`, which does not animate at
   all under Reduce Motion, as in the current app.
8. **A held button changes only its fill.** The label never dims, shrinks or changes weight
   (`PressFillStyle`). A loading button keeps its width and its colors.
9. **Switches are green.** A screen with switches takes `.neutralControlTint()`, so links and
   checkmarks follow the foreground color and switches stay the system's green.
10. **Haptics are gated.** `Haptics` does nothing when the person turned Haptic Feedback off, or
    in Low Power Mode.

## Adding to it

One agent owns the existing files. A feature that needs a token or a component the system lacks
adds it in a new file named for its area (`Tokens/ChiefsPalette.swift`,
`Components/WorkspacesParts.swift`), and it is added to the catalog and to the tables below.

A feature keeps no copy of a component or a token. `CmuxSessionFeature` and `CmuxSettingsFeature`
have none: their buttons, field, code boxes, shake, pressed look, settings rows, avatars, team
row and Mac tag are the ones here, and their sizes, gaps, fades and times are tokens. What stays
in a feature is what only it draws (the welcome's wordmark animation, the appearance tiles'
little pictures) and the words it says.

## The catalog

`DesignCatalog` is a scrolling page of every token and every component in every state: each color
with its name and its value in the current appearance, each type role, the scales, each button
kind in each size at rest, disabled and loading, the marks, the rows on each list column, the
empty, failure and skeleton states, and each spring, played on a tap.

```swift
DesignCatalog()                    // every section, with chips to show one
DesignCatalog(section: "buttons")  // one section
```

Section ids: `colors`, `type`, `metrics`, `buttons`, `marks`, `rows`, `states`, `motion`. An id
the catalog does not have shows every section.

It is the review surface for a change of look: screenshot the section in light and dark, before
and after.

## Tests

`CmuxDesignSystemTests` holds the rules a value can break:

| Suite | What it holds |
| --- | --- |
| `PaletteTests` | Every token's dark and light value; that each differs between appearances; the contrast floor of each text token on each ground; that Increase Contrast brings second lines to 4.5:1; a neutral accent; team colors round-tripping their stored hex. |
| `MetricsTests` | The 4 pt grid; every radius and size; 44 pt touch targets; the list column math at the default text size and its caps at the largest; that a plain row adds up to the row height the skeleton draws. |
| `TypefaceTests` | Each role's text style and weight. |
| `MotionTests` | Each spring; which springs may bounce; loop periods and delays; the Reduce Motion swap; the shake's keyframes; the spinner's geometry; a retry's minimum spin. |
| `HapticsTests` | The settings key, and that the switch turns haptics off. |
| `ComponentTests` | That the gutter keeps its width with no mark; initials; emoji and letter glyphs; status dot colors; presence dots; code entry; the catalog's section ids. |

One known value under WCAG AA is held as it is, because it is the app's: `label2` in light is
3.4:1 on white and 3.3:1 on the grouped gray (it is the system's secondary label). With Increase
Contrast it is 5.2:1 and 4.9:1.

## Token families and where they came from

Paths in the second column are under `cmux-ios/Modules/Sources/CmuxDesignSystem`. Paths in the
third are under `cmux-next-ios/CmuxMobileKit/Sources`.

| Family | Here | Source in the current app |
| --- | --- | --- |
| Color values and resolution (`RGBA`, `ColorToken`) | `Tokens/ColorToken.swift` | `CmuxMobileDesign/Colors.swift` (`CmuxMobileRGBA`, `CmuxMobileColorToken`) |
| Grounds, fills, text, accent, status, overlays (`Palette`) | `Tokens/Palette.swift` | `CmuxMobileDesign/Colors.swift` (`CmuxMobileColors`) |
| Card ground, diff and syntax colors (`Palette.card`, `diff*`, `syntax*`) | `Tokens/Palette.swift` | `CmuxMobileDesign/ChatTokens.swift` |
| Team colors (`Palette.team(hex:)`, `teamChoices`) | `Tokens/Palette.swift` | `CmuxMobileDesign/Colors.swift` (`teamPalette`, `team(_:)`) |
| Monogram gradient (`Palette.monogramTop`, `monogramBottom`) | `Tokens/Palette.swift` | `CmuxMobileChief/ConversationsHome.swift` (`monogramGradient`) |
| Account avatar on the grouped ground (`Palette.avatarOnGrouped`) | `Tokens/Palette.swift` | `CmuxMobileSettings/SettingsScreen.swift` (`UserInitials.onGrouped`) |
| Type roles (`Typeface`) | `Tokens/Typeface.swift` | `CmuxMobileDesign/Theme.swift` (`CmuxMobileTypography`) |
| Spacing, radii, sizes (`Spacing`, `Radius`, `Sizing`) | `Tokens/Metrics.swift` | `CmuxMobileDesign/Theme.swift` (`CmuxMobileMetrics`) |
| Floating action size (`Sizing.floatingAction`) | `Tokens/Metrics.swift` | `CmuxMobileWorkspaces/NewTaskFloatingButton.swift` |
| List column (`ListColumn`, `ListKind`, `.textColumn`) | `Tokens/Metrics.swift` | `CmuxMobileDesign/ListColumn.swift` |
| Plain row geometry (`ListRowMetrics`) | `Tokens/Metrics.swift` | `CmuxMobileDesign/ListColumn.swift` (`CmuxMobileListRowMetrics`); header insets from `CmuxMobileWorkspaces/WorkspacesList.swift` (`SectionTitle`) |
| Conversation column (`ListColumn.conversation`, `avatar`) | `Tokens/Metrics.swift` | `CmuxMobileChief/ConversationsHome.swift` (`MessagesRow`) |
| Springs, shimmer, skeleton delay, shake (`Motion`, `Spring`, `ShakeEffect`) | `Tokens/Motion.swift` | `CmuxMobileDesign/Theme.swift` (`CmuxMobileMotion`, `CmuxMobileSpring`), `CmuxMobileDesign/States.swift` (`ShakeEffect`) |
| Reduce Motion gate (`.motion`, `unlessReduceMotion`) | `Tokens/Motion.swift` | `CmuxMobileDesign/Theme.swift` (`cmuxMobileAnimation`), `CmuxMobileDesign/ReduceMotion.swift` |
| Spinner period (`Motion.spinnerPeriod`) | `Tokens/Motion.swift` | `Packages/Shared/CmuxSpinner/Sources/CmuxSpinner/CmuxSpinnerPeriod.swift` |
| Retry spin, toast time (`Motion.retryMinimumSpin`, `toastDuration`) | `Tokens/Motion.swift` | `CmuxMobileDesign/RetryButton.swift`, `CmuxMobileDesign/States.swift` (`ToastHost`) |
| Haptics and Low Power Mode (`Haptics`, `LowPowerMode`, `.haptic`) | `Tokens/Haptics.swift` | `CmuxMobileDesign/Theme.swift` (`CmuxMobileHaptics`), `CmuxMobileDesign/LowPowerMode.swift` |
| Brand mark geometry and gradient (`BrandMark`) | `Tokens/SessionBrand.swift` | `CmuxMobileOnboarding/WelcomeGlide.swift` (`Chevron`) |
| Half-step gaps (`Spacing.tight`, `snug`, `roomy`) | `Tokens/Metrics.swift` | The 6, 10 and 14 pt gaps written as numbers in `CmuxMobileOnboarding/EmailSignIn.swift`, `CmuxMobileSettings/SettingsScreen.swift`, `SettingsPages.swift`, `DevicesPage.swift` |
| Fades of what cannot be used (`Dimming`) | `Tokens/Metrics.swift` | `CmuxMobileDesign/Buttons.swift` (a disabled primary, 0.4), `CmuxMobileOnboarding/EmailSignIn.swift` (verifying, resend, 0.4), `CmuxMobileSettings/DevicesPage.swift` (a Mac being removed, 0.5) |
| Selection stroke, appearance tile, version line, status dot cap, Account header avatar (`Sizing.selectionStroke`, `appearanceTile`, `versionFooterTop`, `statusDotMax`, `accountHeaderAvatar`) | `Tokens/Metrics.swift` | `CmuxMobileSettings/SettingsScreen.swift` (`AppearanceTiles`, the version footer), `SettingsPages.swift` (Account), `DevicesPage.swift` (the Mac's dot), `CmuxMobileDesign/Materials.swift` (the code box's stroke) |
| Welcome and sign-in sizes and intro times (`WelcomeSizing`, `WelcomeMotion`) | `Tokens/WelcomeTokens.swift` | `CmuxMobileOnboarding/Welcome.swift`, `WelcomeGlide.swift` (`CursorRhythm`), `LaunchMarks.swift` |
| Chiefs list colors, type, sizes (`ChiefsPalette`, `ChiefsTypeface`, `ChiefsSizing`) | `Tokens/ChiefsPalette.swift` | `CmuxMobileChief/ConversationsHome.swift` (the monogram, the row; the swipe tints are the system's blue, orange and indigo) |
| Chief conversation chrome (`Palette.chat*`, `Typeface.chat*`) | `Tokens/ChatTokens.swift` | UIKit's system colors, as `Packages/iOS/CmuxConversation` draws the transcript (added by the Chiefs feature; see the file's note) |
| Workspace tab grid colors (`Palette.tabGrid*`, `tabsAccent`, `tabGroup`) | `Tokens/WorkspaceTabsTokens.swift` | The workspace tabs screen in `CmuxMobileWorkspaces` (added by the Workspaces feature; see the file's note) |

## Components and where they came from

| Component | Here | Source in the current app |
| --- | --- | --- |
| `CapsuleButton`, `CapsuleButtonStyle` | `Components/Buttons.swift` | `CmuxMobileDesign/Buttons.swift` (`PrimaryCapsule`, `SecondaryCapsule`, `TextCTA`, `CmuxMobileCapsuleStyle`), `CmuxMobileDesign/ChatTokens.swift` (`CmuxMobileCapsuleButtonStyle`) |
| `GlassCircleButton` | `Components/Buttons.swift` | `CmuxMobileDesign/GlassCircleButton.swift` |
| `FloatingActionButton` | `Components/Buttons.swift` | `CmuxMobileWorkspaces/NewTaskFloatingButton.swift` |
| `Chip` | `Components/Buttons.swift` | `design/SPEC.md` 4.1 (the current app has no shared chip view) |
| `IconAction`, `IconActionLabel` | `Components/Buttons.swift` | `CmuxMobileDesign/ChatTokens.swift` |
| `RetryButton` | `Components/Buttons.swift` | `CmuxMobileDesign/RetryButton.swift` |
| `PressFillStyle`, `.pressBackground`, `.pressWash` | `Components/PressFill.swift` | `CmuxMobileDesign/PressFillStyle.swift` |
| `Spinner` | `Components/Spinner.swift` | `Packages/Shared/CmuxSpinner` (`CmuxSpinner`, `CmuxSpinnerLayer`) |
| `CmuxMark` | `Components/Marks.swift` | `CmuxMobileDesign/GlassCircleButton.swift` (`CmuxMark`) |
| `Wordmark`, `BrandChevron` | `Components/Marks.swift` | `CmuxMobileOnboarding/WelcomeGlide.swift` (the settled lockup) |
| `StatusDot` | `Components/Marks.swift` | `CmuxMobileDesign/States.swift` (`StatusDot`), `CmuxMobileWorkspaces/WorkspacesList.swift` (the row's discs) |
| `Avatar` | `Components/Marks.swift` | `CmuxMobileChief/ConversationsHome.swift` (`Monogram`), `CmuxMobileSettings/SettingsScreen.swift` (`UserInitials`) |
| `TeamAvatar` | `Components/Marks.swift` | `CmuxMobileDesign/GlassCircleButton.swift` (`TeamAvatar`) |
| `GutterRow` | `Components/Rows.swift` | `CmuxMobileDesign/ListColumn.swift` (`CmuxMobileGutterRow`) |
| `RowText`, `ListSectionHeader` | `Components/Rows.swift` | `CmuxMobileWorkspaces/WorkspacesList.swift` (`WorkspaceRow`, `SectionTitle`) |
| `SettingsIcon`, `SettingsLabel`, `SettingsValueRow`, `DisclosureChevron` | `Components/Rows.swift` | `CmuxMobileSettings/SettingsScreen.swift` (`SettingsIcon`, `SettingsLabel`, `LinkRow`) |
| `StatusBanner` | `Components/Rows.swift` | `CmuxMobileDesign/ConnectionBanner.swift` |
| `Toast`, `.toast` | `Components/Rows.swift` | `CmuxMobileDesign/States.swift` (`CmuxMobileToast`, `ToastHost`) |
| `.switchTint`, `.neutralControlTint`, `GreenSwitchToggleStyle` | `Components/Rows.swift` | `CmuxMobileDesign/Controls.swift` |
| `TeamRow`, `MacPresenceDots`, `MacNameTag` | `Components/TeamParts.swift` | `CmuxMobileDesign/TeamRow.swift`. The initializer without `dots` (no presence line) is for a list that does not know the teams' Macs (Settings → Teams) |
| `UnbrokenText` | `Components/UnbrokenText.swift` | `CmuxMobileDesign/UnbrokenText.swift` |
| `EmptyStateView`, `FailureCard` | `Components/States.swift` | `CmuxMobileDesign/States.swift` (`EmptyState`, `FailureCard`) |
| `Shimmer`, `SkeletonRow`, `SkeletonList` | `Components/States.swift` | `CmuxMobileDesign/States.swift` (`ShimmerModifier`, `SkeletonList`) |
| `.glassCircle`, `.glassCapsule`, `.composerGlass`, `.inputFieldSurface` | `Components/Materials.swift` | `CmuxMobileDesign/Materials.swift` |
| `CodeBoxes`, `CodeEntryCharacters` | `Components/Materials.swift` | `CmuxMobileDesign/Materials.swift` (`CodeBoxes`), `CmuxMobileDesign/CodeEntryCharacters.swift` |
| `WorkspaceSwatch`, `ShimmeringText` | `Components/WorkspacesParts.swift` | `CmuxMobileWorkspaces/WorkspacesList.swift` |
| `ListSeparator` | `Components/ListSeparator.swift` | The system's plain-list separator, measured (added by the list features; see the file's note) |
| `.pullDownSearch(text:)` | `Components/PullDownSearch.swift` | `CmuxMobileDesign/PullDownSearch.swift` |

## Left out on purpose

These are in the current app and are not here: the accent color picker and the blue Send
(`Accent.swift`), the Mac theme and wallpaper backdrops (`MacTheme.swift`, `MacBackdrop.swift`),
agent brand avatars, the "Needs You" glow, site monograms and Chief chat colors.
