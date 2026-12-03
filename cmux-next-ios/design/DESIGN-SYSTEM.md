# The cmux iPhone design system: plan

Status: plan, 2026-12-02. Nothing here is built yet. Owner: Aziz (`azooz2003-bit`).
Companion files: [tokens.json](tokens.json) (draft token source, DTCG 2025.10 format),
[SPEC.md](SPEC.md) (the screen-by-screen contract this system serves).
Every token and component below, in both directions, is drawn in Swift by the DEV-only Design
Catalog (`CmuxMobileDesign/DesignCatalog`, integration lane `ios-next/design-catalog`): Settings ›
Developer › Design Catalog, or `cmux-dev://design-catalog?section=NAME&group=NAME`. The review's
pictures are simulator and iPhone screenshots of that catalog, not mockups.

This plan answers one question: what is the one place the iPhone app's look comes from, what
is in it, and how does every screen get there. It does not restyle the app. Direction A
(below) is today's look with its rules written down and its holes filled.

---

## 0. Decisions at a glance

| # | Decision | Recommendation |
|---|---|---|
| D1 | Which base the design system lands on | `cmux-ios/Modules/Sources/CmuxDesignSystem` from `aziz/ios-v2` (§1.3) |
| D2 | Core look | **A, Quiet Glass**, with five pieces of B folded in. B, Bold Ink, ships as a DEV switch (§9) |
| D3 | Where token values live | One file, `cmux-next-ios/design/tokens.json`, generated into Swift; the values the phone shares with the Mac are checked against `schemas/` (§6.1) |
| D4 | Motion | The Mac's 80/120/180/240 ms scale for everything the app moves by itself; springs with bounce only where a finger lets go (§3.7) |
| D5 | Enforcement | A literal ratchet in CI: raw colours, fonts, paddings, radii, springs outside the design package can only go down (§6.4) |

---

## 1. What exists today

### 1.1 Three copies of one look

| Where | State | What it has |
|---|---|---|
| `cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileDesign` (feat-cmux-next, reset to 11-22 by #73277) | Ships | `Theme.swift` (type, metrics, motion, haptics), `Colors.swift` (tokens with dark, light, Increase Contrast), `Accent.swift` (accent picker), `Materials.swift`, `Buttons.swift`, `States.swift`, `ListColumn.swift`, PagedList. 76 files: tokens, components and unrelated probes (frame logs, latency traces, launch marks) mixed in one target. |
| `aziz/ios-rebuild` (`cmux-ios/Packages/CmuxDesignSystem`, 2 commits, 12-02 16:44) | Superseded | First rebuild attempt: tokens (`ThemeColors`, `ThemeMetrics`, `ThemeMotion`, `ThemeTypography`), 5 component files, a gallery. |
| `aziz/ios-v2` (`cmux-ios/Modules/Sources/CmuxDesignSystem`, 4 commits, 12-02 18:51 to 21:15) | Newest | 13 token files, 11 component files, a 5-file `DesignCatalog`, tests (`PaletteTests`, `TokenTests`, `ComponentTests`), a design-system page (`cmux-ios/docs/design-system.md`) with 10 rules, and a module graph where only `CmuxLiveBridge` may import the old kit. Feature modules: Session, Chiefs, Workspaces, Settings, AppShell. |

`aziz/ios-v2` carried the shipping values over one for one and names, per token family, the
file each came from. It is the superset of `ios-rebuild`.

### 1.2 Raw literals today (inventory)

Counted at `393692ec` (the pre-reset tip), every `.swift` file under `cmux-next-ios/` and
`Packages/iOS/`, tests excluded. Counts are occurrences; "distinct" is the number of different
numbers used.

| Kind | Occurrences | Distinct values | Most used |
|---|---|---|---|
| `.padding(N)` / `.padding(.edge, N)` | 599 | 41 | 16 (115), 12 (83), 8 (70), 6 (47), 4 (43), 14 (42) |
| `spacing: N` | 550 | 20 | 0 (106), 8 (99), 12 (73), 6 (71), 2 (59), 10 (58) |
| `cornerRadius: N` | 118 | 24 | 20 (26), 12 (16), 16 (13), 14 (11), 10 (11) |
| `.system(size: N)` fixed fonts | 133 | 26 | 17 (20), 15 (18), 14 (14), 13 (12), 11 (12) |
| `.font(.textStyle)` direct, not a role | 485 of 871 `.font(` calls | | |
| `UIFont.systemFont(ofSize:)` | 28 | | |
| `frame(width/height: N)` | 306 | 62 | |
| `.opacity(0.x)` | 101 | 30 | |
| Hex colour strings | 315 | 159 | |
| `Color(red:/white:/hex:)` | 178 | | |
| `UIColor(red:/white:)` | 115 | | |
| `Color.red`-style system colours | 138 | | |
| `UIColor.systemX` / `.label` etc. | 134 | | |
| Animation literals (`.spring(`, `.easeInOut(` …) | 52 | durations: 20 distinct | 0.2 s (14), 0.35 (7), 0.25 (7) |
| Direct haptic generators | 34 (+17 raw `.sensoryFeedback`) | | |
| SF Symbols | 302 uses | 130 distinct | |
| Token reads (`theme.colors` …) | 1,142 | | |

**The ratchet metric** (§6.4) counts nine kinds: numeric padding, non-zero spacing, corner radius, fixed
font size (SwiftUI and UIKit), colour constructors, hex strings, raw animation curves and direct
haptic generators. At 393692ec it is **1,884** in all, **1,644** outside `CmuxMobileDesign`. By
module: AgentChat 332, Workspaces 208, `Packages/iOS/CmuxConversation` 166, the design target
itself 149, Shell 128, `Packages/iOS/CmuxTabsKit` 106, Chief 96, Settings 71, Terminal 59,
Onboarding 53, NotificationContent 45, Voice 44, Artifacts 36, Feed 31, Diff 29, BrowserStream
26, Markdown 20, others under 16.

On `aziz/ios-v2` the same metric outside `CmuxDesignSystem` is **102** (Chiefs 40, Settings 19,
Workspaces 16, Session 9, LiveBridge 9, Fixtures 5, PagedList 4), against 454 token reads. The
rebuild already removed most of the drift; the ratchet (§6.4) starts there.

### 1.3 Recommended base (D1)

**The design system lands on `aziz/ios-v2`, in `cmux-ios/Modules/Sources/CmuxDesignSystem`.**

- It is the newest work, already separates tokens, components and catalog, already has tests,
  and its module graph makes "features import only the design system" a compiler fact.
- `ios-rebuild` is folded in: nothing in it is missing from `ios-v2`. Its branch can be closed.
- `CmuxMobileDesign` on feat-cmux-next gets no new components. Until the rebuilt app replaces
  it, it receives only token value changes (generated from the same `tokens.json`, §6.1), so
  the shipping app and the rebuild never disagree on a value.
- The packages the phone shares with other teams (`Packages/iOS/CmuxTabsKit`,
  `Packages/iOS/CmuxConversation`) do not import the design system (they are used unmodified,
  through their public API). They take a small `Appearance` value at their boundary (colours,
  fonts, radii), which the app builds from tokens. Their own literals are counted in the ratchet
  as a separate line, owned by their teams.

This PR (the plan) goes into feat-cmux-next because that is where `cmux-next-ios/design/`
lives. Phase 1 of the migration is the first code, and it lands with `ios-v2`.

---

## 2. Principles

Each principle has a do and a don't from this app. They sit under the Mac's P1 to P12
(`design/principles.md`) and add what a phone needs.

1. **Content is the interface; chrome floats.** Grounds are true black and white, rows and
   cards are opaque, and only the navigation layer is glass.
   Do: the transcript scrolls under the glass toolbar with the soft edge. Don't: a glass row
   in the Chiefs list, or a glass card inside the composer.
2. **No hue without a reason.** The accent is neutral ink. A colour appears only for status, a
   team's own colour, the colours of code and the brand mark.
   Do: the send circle is white in dark, black in light. Don't: a blue Send or blue links in
   chrome (Leo, 2026-10-31).
3. **State is a symbol, and only when you might act** (Mac P3). Running is the spinner,
   idle shows nothing, needs-you is the one state that speaks.
   Do: an amber dot plus "Needs you" on a Chief row. Don't: a green "Idle" label on every row.
4. **What the reader sees moves only because of the reader.** Off-screen arrivals, reorders,
   page loads and count changes never move the visible rows; unseen arrivals show as a count.
   Do: the "3 new" pill. Don't: a list that hops one row when an agent above the fold finishes.
5. **One way to go deeper, one way back.** Drill-down is a push in a navigation stack with
   swipe-back. Sheets are for making or choosing something, not for reading.
   Do: tapping a workspace pushes it. Don't: a full-screen cover for a chat.
6. **Make it now, ask later.** Creating something is one tap with no form; long-press offers the
   other kinds.
   Do: + makes a chat at once; hold + for "New workspace", "New terminal". Don't: a "New chat"
   sheet with a name field.
7. **Every setting the reader can change is a first-class state.** Dark, light, Increase
   Contrast, Reduce Transparency, Reduce Motion, Bold Text, text size xSmall to AX5, landscape,
   iPad: each has a correct, tested frame.
   Do: a 36 pt circle gets a 44 pt hit area and the row wraps at AX3. Don't: a fixed 15 pt font
   in a row title.
8. **One product with the Mac.** The same words, the same state colours, the same durations,
   the same corner curve. Where iOS has a system control, the system control wins over a Mac copy.
   Do: the unread dot is the Mac's unread blue. Don't: a Mac 28 pt row height on a phone.

---

## 3. Foundations

Exact values are in [tokens.json](tokens.json). Tables here give the shape and the rules.

### 3.1 Colour

Modes: `dark`, `light`, `darkHC`, `lightHC` (Increase Contrast). Every token has dark and light;
the HC modes exist where the token's contrast rises.

| Role | Tokens | Dark | Light | Notes |
|---|---|---|---|---|
| Grounds | `bg`, `bgGrouped` | #000000, #000000 | #FFFFFF, #F2F2F7 | |
| Surfaces | `surface`, `surfaceRaised`, `sheet`, `card`, `codeBg`, `bubble` | #1C1C1E, #2C2C2E, #1C1C1E, #1C1C1E, #1C1C1E, #2C2C2E | #FFFFFF, #F2F2F7, #FFFFFF, #F2F2F7, #F5F5F7, #EDEDED | Opaque. |
| Ink washes | `fill.rest`, `fill.selected`, `fill.pressed` | white 8%, 16%, 22% | black 5%, 9%, 13% | Pressed changes only the fill. |
| Lines | `separator`, `cardStroke` | #38383A, white 10% | #C6C6C8, black 8% | HC: #545458 / #8E8E93; stroke 30% / 28% (new). |
| Text | `label`, `label2`, `label3`, `legal` | white; #EBEBF5 at 60, 30, 60% | black; #3C3C43 at 60, 30, 78% | HC: label2 70 / 75%, label3 42 / 45%. |
| Accent | `accent`, `onAccent` | white, black | black, white | Neutral by default; Settings › Appearance may name a hue. |
| Status | `success`, `danger`, `dangerText`, `warning`, `needsYou`, `unread` (new), `offline` | #30D158 #FF453A #FF453A #FFD60A #FF9F0A #0A84FF #48484A | #34C759 #FF3B30 #D70015 #FFCC00 #C93400 #007AFF #C7C7CC | Never the only signal. |
| Agent state (new family) | `running`, `idle`, `needsInput`, `error`, `done` | aliases | aliases | Same five states as the Mac sidebar. |
| Diff, syntax | `diff.*`, `syntax.*` | | | Syntax yields to the terminal theme's ANSI 1-6 when the Mac has sent one. |
| Team | 13 colours | | | The only saturated hues in chrome. |
| Overlays | `scrim`, `shimmerBand` | black 40%, white 6% | black 20%, black 4% | |

**Contrast rules.** Body text 4.5:1 on its ground in every mode; `label2` in light is 3.4:1 on
white (the system's own secondary label), accepted, and raised over 4.5:1 under Increase
Contrast. Non-text marks (dots, chevrons, focus) 3:1. Status words on glass mix the hue with
ink so they keep 3:1 over the worst backdrop (Mac `glassInk.status`).

**Terminal palette interplay.** Chrome never takes the terminal background. The terminal
screen does: its ground, the key bar tint and the composer on that screen come from the Mac's
active terminal theme through `Packages/Shared/CmuxTheme` (`ThemeTokens.derive`), the same code
the Mac runs. Before the Mac has sent a theme, the screen uses the Mac's defaults (Apple System
Colors, dark #1E1E1E / light #FEFFFF, in tokens.json `terminal.*`). The page edge between a
black app ground and a #1E1E1E terminal is a hard scroll edge, not a fade.

### 3.2 Typography

SF Pro and SF Mono, nothing bundled, never a serif (Aziz, 2026-11-18). Every role is a Dynamic
Type text style, so every word scales from xSmall to AX5.

| Role | Text style | Large size / leading | Weight | AX5 size | Use |
|---|---|---|---|---|---|
| `largeTitle` | largeTitle | 34/41 | bold | 60 | Root titles (system) |
| `heroTitle` | title | 28/34 | bold | | Empty and hero |
| `welcomeTitle` | title | 28/34 | semibold | | Welcome, first run |
| `sidebarTitle` | title2 | 22/28 | semibold | | Team drawer |
| `sheetTitle` | title3 | 20/25 | semibold | | Sheet headers |
| `screenTitle` | headline | 17/22 | semibold | 53 | Inline titles, CTA labels |
| `body` | body | 17/22 (+6 line spacing for prose) | regular | 53 | Transcript |
| `rowTitle` | body | 17/22 | regular, semibold when unread | 53 | List rows |
| `rowSubtitle` | subheadline | 15/20 | regular | | Second lines |
| `chip` | subheadline | 15/20 | medium | | Chips, pills |
| `meta` | footnote | 13/18 | regular, monospaced digits | 44 | Timestamps, counts |
| `sectionHeader` | footnote | 13/18 | semibold | 44 | List section headers |
| `badge` (new) | caption | 12/16 | semibold, monospaced digits | 43 | Count badges |
| `legal` | caption2 | 11/13 | regular | 40 | Small print |
| `code` | footnote, mono | 13/18 | regular | 44 | Code, diffs, paths |
| `diffGutter` | caption2, mono | 11/13 | regular | | Line numbers |
| `codeDigit` | title2, mono | 22/28 | medium | | Code entry |

Rules: a fixed point size only for a glyph sized to its container (an avatar's initial). Mono
only for strings that came from a terminal (code, paths, branch names, commands), never for
headers or decoration. Counts and clocks use monospaced digits so they do not jiggle. Bold
Text is honoured by using weights, not fonts with a weight baked in. At AX sizes, rows switch
from a horizontal to a stacked layout (`ViewThatFits` or `dynamicTypeSize.isAccessibilitySize`).

### 3.3 Spacing and grid

A 4 pt grid with one 2 pt half step. Steps 1 to 6 equal the Mac's `--ds-space-1..6`.

| Token | half | 1 | 2 | 3 | 4 | margin | 5 | 6 | 7 |
|---|---|---|---|---|---|---|---|---|---|
| pt | 2 | 4 | 8 | 12 | 16 | 20 | 24 | 32 | 48 |

`margin` (20) is the screen side margin: toolbar circles, text columns and capsules start
there. Lists keep one text column (`ListColumn`: plain 32 pt gutter, grouped 22 + 14,
conversation 26 + avatar + 12), and the gutters grow with text size. Today's 41 distinct
padding values collapse onto these nine; the odd ones (3, 5, 6, 7, 9, 10, 11, 14, 15, 18, 26 …)
each get a token or a fix in the migration.

### 3.4 Radii

All continuous (squircle). Nested shapes are concentric: an inner shape's radius is the outer's
minus the inset (`ConcentricRectangle`, `.containerConcentric`), never a separate number.

| Token | xs | tag | press | avatar | codeBox | input | card | composer | group | capsule |
|---|---|---|---|---|---|---|---|---|---|---|
| pt | 4 | 6 | 8 | 10 | 12 | 14 | 20 | 24 | 26 | full |

`tag` and `press` equal the Mac's `md` and `lg`. A tab-grid card follows the display corner
minus its inset (concentric), so a card reads as a small screen. Capsules are for chips,
badges, one-line glass controls and the system's own glass buttons; a multi-line surface is
never a capsule. Today's 24 distinct radii collapse onto these ten.

### 3.5 Elevation and glass

Depth comes from glass, not shadows.

| Role | Material | Where |
|---|---|---|
| `glass.system` | system | Toolbars, tab bar, menus, partial sheets, search field. Never set bar backgrounds. |
| `glass.control` | `.regular.interactive()` | Glass circles outside toolbars: jump to bottom, floating action, terminal joystick, keyboard toggle |
| `glass.composer` | `.regular` | The composer card (holds a text view, so not interactive) |
| `glass.notice` | `.regular` | Banners and toasts |
| `elevation.1`, `.2` | shadow 0/1/2 and 0/2/6 | Content that lifts: a context-menu preview |
| `elevation.lift` | shadow 0/8/24 at 30% | A dragged tab card only |

Rules: never glass on glass; never glass in the content layer; groups that morph sit in one
`GlassEffectContainer(spacing: 12)` with `glassEffectID`. Clear glass is not used (our content
is text). Reduce Transparency: system glass goes opaque by itself; our glass falls back to
`surface` plus `cardStroke`. Increase Contrast: our glass gets the 1 pt `cardStroke`. iOS 27
moves the default scroll edge to a hard edge and lets the reader choose how clear glass is;
the catalog shows both ends of that slider.

### 3.6 Iconography

SF Symbols only; custom assets only for the brand mark and sign-in provider logos.
Weight matches the text beside it (regular; semibold only in the 36 pt primary circle).
Rendering monochrome in `label`; hierarchical only for multi-layer status symbols; palette and
multicolor never in chrome. Toolbar symbols 17 pt; row icons 17 pt in a 22 pt frame, growing to
34 pt. Filled variants only for the selected tab and toggled toolbar items. Symbol effects:
`.replace` for state swaps (copy → checkmark), `.bounce` once for a successful action, never a
loop except the live spinner. The symbol table in SPEC §2.5 becomes a generated `Symbol` enum,
so the 130 distinct names in use today are typed and the catalog shows each.

### 3.7 Motion

| Token | Value | Use |
|---|---|---|
| `duration.quick` | 80 ms | Pressed fills, anything leaving |
| `duration.micro` | 120 ms | Small arrivals: chip, popover |
| `duration.standard` | 180 ms | Structural: row moves, folds |
| `duration.large` | 240 ms | The ceiling for the app's own moves |
| `ease.out` / `ease.settle` | (0, 0, .58, 1) / (.16, 1, .3, 1) | Enter / folds |
| `spring.snap` | 180 ms, bounce 0 | Icon swaps, chip select (was 250 ms) |
| `spring.smooth` | 240 ms, bounce 0 | Expand, composer grow (was 350 ms) |
| `spring.arrive` | 240 ms, bounce 0 | Toast, permission card (was 350 ms / 0.12) |
| `spring.screen` | 240 ms, bounce 0 | Team switch (was 500 ms) |
| `spring.drawer` | 420 ms, bounce 0, carries velocity | Sidebar release |
| `spring.springBack` | 300 ms, bounce 0.15 | Joystick, rubber band (was 0.3) |
| `sendPop` | 450 ms, (.34, 1.3, .64, 1), from 0.92, 6 pt low | A sent prompt, as on the Mac |
| `spinnerPeriod` | 2,000 ms | Every spinner, as on the Mac |
| `shimmerPeriod`, `skeletonDelay`, `toast` | 1.6 s, 250 ms, 3 s | |
| keyboard | system | Ride the keyboard's transaction; never animate separately |

Rules: the durations equal the Mac's motion scale. Nothing the app moves by itself bounces; a
release that carries a finger's velocity may. Animate transform and opacity, not layout.
Reduce Motion: translation and scale become a crossfade of `quick` to `standard`, loops stop
(the spinner holds a static frame, the shimmer stops), and the final frame is the same.
The speed-up (snap 250 → 180 ms, gentle 500 → 240 ms) is the one visible change in Direction A
and goes behind its own switch first (`design.motion`, §6.5).

### 3.8 Haptics and sound

| Event | Feedback |
|---|---|
| Send, submit, approve | impact light |
| Stream starts | selection, once per turn, never per token |
| Permission or question arrives on its screen | warning |
| Error (send, pair, code) | error |
| Pairing, sign-in | success |
| Team switch, chip, segment, picker | selection |
| Sidebar crosses its open point, pull to refresh arms | impact light at 0.5 |
| Copy | impact light at 0.7 plus the symbol swap |
| Terminal key bar | impact light at 0.5 (setting Key clicks) |

All gated by Settings › Haptic feedback and off in Low Power Mode. Every haptic goes through
`Haptics` (34 direct generators today go to 0). **Sound: none.** No UI sounds; the keyboard's
own clicks and the system notification sound only.

---

## 4. Components

Every component lives in `CmuxDesignSystem/Components`, takes plain values (no domain types),
and has a catalog page and snapshot tests for each state below. "States" lists only those that
apply. Every component honours: VoiceOver label and traits, 44 pt hit area, Dynamic Type to
AX5, both appearances, Increase Contrast, Reduce Transparency, Reduce Motion.

| Component | Anatomy | Sizes | States | Accessibility |
|---|---|---|---|---|
| **CapsuleButton** (primary, secondary, text, destructive) | label, optional leading symbol, optional spinner | large 52, bar 48, inline 40, compact 34 | default, pressed (fill only), disabled (label3 on fill.rest), loading (spinner replaces label, width held), success flash | Button trait; loading reads "Signing in"; width never jumps |
| **GlassCircleButton** | symbol in `glass.control` circle | 44, 36 (hit 44) | default, pressed (system glass), disabled, badged, working (16 pt spinner disc) | label required ("Back", "New chat") |
| **FloatingActionButton** | 56 pt glass circle + symbol; long-press menu | 56 | default, pressed, menu open, hidden while scrolling down | label + "Hold for more" hint |
| **IconAction** (answer actions) | 16 pt symbol, 44 target | one | default, pressed, done (symbol swap 1.5 s) | label changes with state |
| **Toolbar / nav bar** | system toolbar: leading circle, principal title or menu, trailing group (max 2) | system | default, scrolled (edge effect), search active, editing | system |
| **Tab bar** | system `TabView`, 3 tabs (Chiefs, Workspaces, Settings), search role later | system | default, minimized on scroll (Chiefs, Workspaces), bottom accessory (live-agent strip, later), badge | filled symbol when selected; badge count read |
| **GutterRow / PagedList rows** | gutter mark, title, subtitle, trailing meta, swipe actions (trailing only), context menu | 48 one line, 60 two lines, grows | default, pressed, selected, unread, editing (reorder), swiping, skeleton, failed (inline retry) | one element per row; marks combined into the label ("Needs you"); custom actions mirror swipes |
| **ChiefRow** | avatar 45 (64 max), unread dot in 26 gutter, name, last line, time | 60+ | + typing (shimmering subtitle), needs-you | "Release checklist, needs you, 2 minutes ago" |
| **WorkspaceRow** | swatch/icon in gutter, name, status line, Mac tag | 60+ | + running (spinner), offline Mac | Mac name and status read |
| **Tab-grid card** (CmuxTabsKit, via `Appearance`) | concentric card, title strip, live thumbnail, close, pane-stack depth | 2 columns portrait, 3-4 landscape/iPad | default, pressed (scale 0.97), selected (2 pt ink ring), dragging (`elevation.lift`), closing, stacked (n panes), snapshot loading, snapshot failed | "Terminal, zsh, 3 panes, selected" |
| **Card** (transcript: tool call, plan, permission, failure) | `card` ground, 20 radius, header row, body, actions | full column | collapsed, expanded, running, done, failed, needs-you | header is a button with expanded state |
| **Sheet** | system sheet, grabber, title, content, docked CTA | medium, large | presenting, dirty (confirm on swipe), loading | title is a header |
| **Menu** | system `Menu`, sections, checkmarks, destructive last | system | default, with header (timestamp) | system |
| **Chip / filter** | label, optional symbol, optional count | 36 | default, selected (accent fill), pressed, disabled | selected trait |
| **Badge** | count or dot | 18 min, dot 8/10 | count, 99+, dot | read with its parent |
| **StatusDot** | 8 pt dot in agent-state colour | 8, 10 unread | each agent state | never alone: parent label carries the word |
| **Search field** | system searchable, pull-down reveal | system | idle, focused, typing, results, no results | system |
| **Composer** | `glass.composer` card: text view, controls row (+, model pill, mic, primary circle), attachments strip | min 96, grows to 40% height | empty, typing, multi-line, attachments, sending (primary = stop), disabled (no Mac), collapsed capsule (48), offline | send button reads "Send"; stop reads "Stop" |
| **Chat bubble / transcript block** | reader bubble (`bubble`, 20 radius, 80% max width), agent prose (no bubble), code card, diff block, tool row | column | streaming, done, failed (retry), selected (context menu lift), sendPop arrival | each turn one element; code card copy action |
| **Terminal chrome** | terminal ground from theme, key bar (glass), joystick, keyboard toggle, fit-to-phone toggle | | connected, reconnecting (warning banner), alt-screen (hard edge), read-only | key bar keys labelled ("Escape", "Control") |
| **Toast / banner** | `glass.notice` capsule, symbol, text, action | 36 one line, grows | info, success, warning (reconnecting), error, offline (persistent) | announced with `AccessibilityNotification.Announcement` |
| **Empty / loading / error states** | 28 pt symbol, title, one line, CTA; skeleton rows after 250 ms; failure card with Retry | 300 wide | empty, loading (skeleton), failed (retry spinning ≥450 ms), offline | heading trait on title |
| **Onboarding page** | brand mark, `welcomeTitle`, rows (symbol + text), docked CTA; nothing above "Continue with…" but the mark and one line | | default, AX (art hidden), loading CTA | page order matches reading order |
| **Settings row** | 22 pt icon column, label, value or chevron or switch | 52 | default, pressed, disabled, destructive (Sign out, red, alone), value loading | switch value read |
| **Switch** | system `Toggle`, green when on (`.neutralControlTint()` keeps links neutral) | system | on, off, disabled, pending | system |
| **Switches page** (Settings › Developer › Switches) | one picker row per `DevSwitch`, current value, reset | | default, changed (dot), unknown stored value | DEV builds only |
| **Code entry** | 6 boxes 48×56, 12 radius, 8 gap | | empty, typing, filled, invalid (shake + error), verifying | one field; reads "code, 3 of 6" |
| **Avatar / TeamAvatar / CmuxMark / Wordmark** | initials on monogram gradient; team colour + emoji/letter | 45, 36, 28 | default, presence dots (≤5) | name read |
| **Spinner** | 2 s turn | 12, 16, 20 | spinning, static (Reduce Motion) | "Working" |

---

## 5. Patterns

**Navigation.** Three tabs. Each tab is a `NavigationStack`; every drill-down is a push with
swipe-back. Sheets for creating or choosing. The team drawer pans from the leading edge, so
lists have no leading swipe actions. Routes are data, so a link or notification sets a path.

**Creation.** One tap creates with defaults and opens the new thing; long-press the create
button for other kinds. Optimistic: the row exists at once, in a pending style; a failure turns
it into an inline retry, never a modal.

**Errors, offline, reconnecting.** Three levels. A row-level failure is an inline retry. A
screen-level failure is a failure card. A connection problem is a single banner under the
toolbar ("Reconnecting to Mac mini…", then "Offline"), one at a time, never a modal. Cached
content stays visible and readable; actions that need the Mac are disabled with the reason.
Never a placeholder that lies: loading, loaded, empty and failed are distinct states.

**Permissions.** Ask in context, after the reader's own action (camera when they tap Scan,
notifications after the first agent asks). A pre-prompt card says why in one line; after a
denial, the same card links to Settings. An agent's permission ask is a transcript card with
`needsYou` and the warning haptic.

**Long lists.** Every list that can grow is a `PagedList` with a memory cap. Viewport rule
(§2.4). Skeletons after 250 ms, never before. Pull to refresh where data can be stale.

**iPad and landscape.** Chat and terminal rotate. iPad gets a `NavigationSplitView` (list +
detail) at regular width; the tab grid goes to 3 or 4 columns; the composer caps at a 720 pt
reading column. iOS 27's iPhone landscape sidebar is evaluated in phase 6, not assumed.

---

## 6. Architecture

### 6.1 One token source (D3)

```
cmux-next-ios/design/tokens.json          ← the one source (DTCG 2025.10, modes in $extensions)
        │  scripts/cmux-next/gen-ios-tokens.py   (same family as gen-design-scale-swift.py)
        ├─► cmux-ios/Modules/Sources/CmuxDesignSystem/Tokens/*.generated.swift   (the rebuild)
        ├─► CmuxMobileDesign/Tokens.generated.swift                              (the shipping app, until replaced)
        └─► check: values shared with the Mac equal schemas/motion-scale, schemas/design-scale
```

- The generator is Python in `scripts/` (a build tool, not app logic), like the Mac's
  `gen-design-scale-swift.py`. It writes Swift `enum`s with `static let` values and a `ColorToken`
  carrying dark, light and HC values. Generated files are committed and a CI check fails when they
  drift from `tokens.json`.
- Shared values are not copied by hand: the spacing steps, motion durations, eases and the
  spinner period are checked against the Mac's `schemas/`. The phone keeps its own type scale
  (Dynamic Type) and its own control sizes (touch), because those are platform facts.
- Colours that come from the terminal theme are not tokens: they go through
  `Packages/Shared/CmuxTheme`, which both apps already share.
- Swift stays a thin host: tokens are data, components are views with no logic beyond layout.
  Anything that decides (which status a row shows, when a banner appears) lives in the model
  layer or Rust, not in the design system.

### 6.2 Package layout

```
CmuxDesignSystem/
  Tokens/        generated: Palette, Typeface, Spacing, Radius, Sizing, Motion, Haptic, Symbol
                 hand-written: ColorToken resolution, Motion gates (.motion, Reduce Motion), Haptics gate
  Components/    Buttons, Rows, Cards, Chips, Badges, Composer parts, Notices, States, Marks, Inputs
  Catalog/       DesignCatalog: every token and component in every state (§6.3)
  Variants/      Direction (A/B) and per-component variant resolution read from devswitch.* (§6.5)
Tests/CmuxDesignSystemTests/   value tests (contrast, grid, sizes), snapshot tests (§6.3)
```

Feature modules depend on `CmuxDesignSystem` and nothing else for look. The module graph
already forbids features from importing the old kit.

### 6.3 Catalog and snapshot tests

- **Living catalog**: `DesignCatalog` (exists on `ios-v2`), reached from Settings › Developer ›
  Design Catalog in DEV builds and `cmux-dev://design-catalog?section=&group=` (a first version,
  drawn from these tokens, is on the lane `ios-next/design-catalog`). The toolbar and tab bar page opens
  a real `TabView` root of its own, at rest or scrolled, since a `NavigationStack` cannot nest in a pushed page. Sections: colours, type, metrics,
  motion (tap to play), haptics (tap to feel), symbols, and one page per component showing
  every state. Each page has toolbar toggles for appearance, text size (xSmall, Large, AX3,
  AX5), Increase Contrast, Reduce Transparency, Reduce Motion and direction A/B, so a reviewer
  can sweep a component without leaving the page.
- **Snapshot matrix**: every component × every state in §4 × {dark, light} × {Large, AX3} ×
  {A, B}, plus darkHC/lightHC and AX5 for text components. Rendered with `ImageRenderer` in the
  kit test target on CI simulators (never on a person's Mac), compared against committed
  references with a perceptual threshold. About 40 components × 5 states × 8 = 1,600 images; they
  run sharded and only for components a diff touches (FlowSuite's path selection).
- **Value tests** (exist on `ios-v2`, extended): contrast floors per mode, the 4 pt grid, 44 pt
  hit targets, durations equal the Mac's schema, no spatial spring bounces except `springBack`.

### 6.4 Lint and the ratchet

A check, `scripts/ios/design-literals.py`, counts raw design literals outside
`CmuxDesignSystem` (and outside `CmuxMobileDesign` on the shipping app). The gated metric is the
nine kinds of §1.2: numeric `.padding`, non-zero `spacing:`, `cornerRadius:`, `.system(size:)` and
`UIFont.systemFont(ofSize:)`, colour constructors, hex strings, raw `.spring(`/`.easeInOut(`, and
direct feedback generators. Named system colours, `.font(.textStyle)` outside a role and raw
`systemName:` strings are reported too and join the gate in phase 4, once roles and the `Symbol`
enum exist. It writes
`cmux-next-ios/design/literal-baseline.json` with a count per module and kind.

- CI fails when any module's count goes **up**; it passes and asks for a baseline update when a
  count goes down (the ratchet only turns one way).
- An exception is a line comment `// design-literal: <reason>` (a glyph sized to its container,
  a measured system metric), counted separately and listed in the catalog.
- Baselines: shipping app 1,644 outside its design target (339 of them in the shared
  `CmuxTabsKit` and `CmuxConversation`, tracked as their own lines); rebuild 102. Target: rebuild
  0 by the end of phase 4; shipping app frozen (it only goes down as screens move to the rebuild).
- A SwiftLint-style custom rule gives the same message in the editor, but the CI script is the
  gate, so it works without SwiftLint installed.

### 6.5 Runtime variants in the combined DEV build

The catalog in `CmuxMobileModel/DevSwitches.swift` (PR #73310) gets design entries:

| Switch | Options (default first) | What it flips |
|---|---|---|
| `design.direction` | `a` (Quiet Glass), `b` (Bold Ink) | The whole token set: `Palette`, `Radius`, `Typeface`, `Sizing` resolve through `Direction.current` |
| `design.motion` | `mac` (80-240 ms), `today` (250-500 ms) | Spring durations only |
| `design.rowDensity` | `standard` (48/60), `compact` (44/56) | List row minimums |
| `design.composerShape` | `card` (24), `tight` (12) | Composer radius and collapsed shape |
| `design.status` | `dotLabel`, `chip` | How needs-you and error show in rows |

Mechanics: tokens are read through a small resolver (`Palette.bg` → the active direction's
value). The resolver reads `devswitch.design.*` from `UserDefaults` once per change and
publishes an `@Observable` `DesignVariant`, so a flip redraws live with no relaunch. Release
builds compile the resolver down to direction A constants (`#if DEBUG || DEMO`), so B costs
nothing in shipped code. Aziz flips with Settings › Developer › Switches,
`cmux-dev://switch?name=design.direction&value=b`, or `cmux-next-ios/scripts/switch.sh`.

---

## 7. Migration

Ordered by how much of the app a reader sees and how risky the change is. Each phase is one
or more PRs onto the rebuild base (`ios-v2`'s branch, then feat-cmux-next when it lands).

| Phase | What | PRs and size | Parallel agents | Acceptance |
|---|---|---|---|---|
| 0 | This plan; pick the direction | 1 doc PR | 1 | Aziz picks A or B |
| 1 | Token pipeline: `tokens.json` → generator → generated Swift in `CmuxDesignSystem` and `CmuxMobileDesign`; parity check with `schemas/`; `design-literals.py` and baselines in CI | 2 PRs, ~600 lines each | 2 (generator; literal check) | Generated Swift equals today's values (value tests unchanged, zero snapshot diffs); CI fails a PR that adds a literal |
| 2 | Variant resolver + `design.*` switches + catalog toggles (appearance, size, HC, RT, RM, direction) | 1 PR, ~500 lines | 1 | Every catalog page flips live; Release build has no B code (symbol check) |
| 3 | Component completion: the §4 rows `ios-v2` lacks (Badge, Chip states, Card family, tab-grid `Appearance`, Composer parts, notices), each with catalog page and snapshots | ~8 PRs, 200-400 lines | 4 (rows and badges; cards; composer and notices; tabs and conversation `Appearance`) | Each component × state × appearance × size has a reference image |
| 4 | Screens to zero literals, most visible first: Chiefs list and conversation → Workspaces list and tab grid → Settings → Session/onboarding → terminal chrome | 5 PRs, one per feature, 150-400 lines | 5 (one per feature) | Module literal count 0 (or listed exceptions); FlowSuite screenshots unchanged except named `Visual-change:` lines |
| 5 | Direction B built through the resolver (overrides only), plus motion change behind `design.motion` | 2 PRs | 2 | B renders every catalog page with no layout break at AX3; A unchanged |
| 6 | iPad split view, landscape grid, iOS 27 glass slider and hard scroll edge pass | 2-3 PRs | 2 | Catalog and FlowSuite on iPad and iOS 27 simulators |
| 7 | Retire `CmuxMobileDesign` components as the rebuild replaces screens; shipping-app baseline goes to 0 by deletion | follows the rebuild | | `CmuxMobileDesign` holds no component |

The ratchet metric is the single number reported every phase: raw design literals outside the
design system, per app. Rebuild: 102 → 0 by phase 4. Shipping app: 1,644 frozen, then 0 by
deletion.

What is risky: phase 4 Chiefs (the conversation is the most used screen, and the transcript
belongs to `CmuxConversation`); the motion change (felt everywhere, hence its own switch); and
the tab grid (another team's package, changed only through its public `Appearance`).

---

## 8. Not in this plan

Live Activity and widget looks (their own spec); App Store screenshots; a user-facing theme
picker beyond the existing accent and appearance settings; custom fonts of any kind.

---

## 9. Two directions, judged

Both directions keep the same components, the same neutral accent, SF Pro and Dynamic Type.
They differ in what carries hierarchy.

**A, Quiet Glass.** True black and white grounds; Liquid Glass on the navigation layer only;
opaque rows and cards; concentric continuous corners (card 20, composer 24, group 26); colour
only for status, team and code; semibold titles; mono only for terminal strings; status as a
dot plus a tinted word for needs-you.

**B, Bold Ink.** Off-black #0A0A0B and off-white #FAFAFA grounds; opaque ink chrome (solid
bars); heavier type (heavy large titles, semibold row titles, mono uppercase section headers
and metadata); the Mac's radii (control 8, card 12, composer 12, rect buttons); status as solid
chips; 14% hairlines; denser rows (44/56); the Mac's 80-240 ms motion everywhere.

Judged with the design-propose method (a challenge, then five lenses scoring P1 to P12 of
`design/principles.md` plus subtlety, -2 to +2):

| | A | B |
|---|---|---|
| Mean total | 5.8 | 1.8 |
| Votes | 4 | 1 (the principles lens: B's one corner and motion system with the Mac) |
| Would people care which ships | yes, 5 of 5 | |
| Outcome | **A stays the default** | rejected as default; ships as `design.direction=b` |

Why A: it is the subtle form, it works with the system's glass instead of covering it, and every
correction is a token change rather than a restyle. Why not B: solid chips, heavy hairlines and
heavy titles are the loud form; opaque bars fight iOS 26/27 toolbars and need work every OS
release; mono metadata is wider and truncates sooner on a phone.

**Taken from B into A** (already in tokens.json):

1. Durations from the Mac's motion scale for everything the app moves by itself (§3.7).
2. One corner rule: concentric radii from the container, and capsules only for one-line
   surfaces, chips and badges.
3. Mono only for strings that came from a terminal; monospaced digits for counts and clocks.
4. Needs-you as the one state that speaks: a tinted label, not a solid chip.
5. The design's reasons written in cmux's own terms (Mac principles plus iOS behaviour); SPEC
   §1's comparison tables become references, not reasons.

Left for a side-by-side in the DEV build rather than decided here: row density
(`design.rowDensity`) and the composer's corner (`design.composerShape`).

**Pick:** A (recommended) or B. Whichever is not picked stays one switch away in DEV builds.
