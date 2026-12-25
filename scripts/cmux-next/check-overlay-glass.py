#!/usr/bin/env python3
# Reads (scripts/ci/guard_step_inputs.py; check_pool_affected.py --verify --match check-overlay-glass.py holds it):
# guard-inputs: Packages/macOS/CmuxNext/Sources/**/*.swift
"""Fails when cmux NEXT's Swift paints a floating surface solid instead of the shared glass.

Leo 2026-10-21: "STOP DOING SOLID. WE HAVE GLASS, SO JUST USE GLASS." Popovers, tooltips, hover
cards, menus and the sidebar's cards are the shared glass: `Glass.makeOverlayPanel` (themed Liquid
Glass, or `.neutralGlass(FloatingGlassStyle)`), the tooltip's frost (`TooltipSurface`) or the
sidebar cards' veil (`CardSurfaceView`). ccde782cb51 laid a mostly opaque card fill on every overlay
and turned them solid again without anyone noticing; this check names every solid fill so a new one
cannot land unseen. The no-opaque-glass ast-grep rule catches an opaque tint on a glass view itself;
this one catches the solid colors and switches that sit beside or replace the glass.

Rules (Packages/macOS/CmuxNext/Sources, Swift; comment lines are ignored):
  popup-surface    Palette.popupSurface, fillWithPopupSurface(...) or opaqueOverlayFill(...): the
                   always-solid popup surface (Reduce Transparency's).
  elevated-fill    Palette.elevatedBackground used as a fill (backgroundColor, fillColor,
                   .background(...)): an opaque card color.
  system-solid     NSColor.windowBackgroundColor / controlBackgroundColor / textBackgroundColor /
                   underPageBackgroundColor, unless at an alpha under 0.6.
  always-opaque    ReduceTransparency.alwaysOpaque: a surface that ignores the glass.
  card-fill        makeOverlayPanel(cardFill: true): the mostly opaque CardMaterial fill on glass.
  swiftui-solid    a SwiftUI .background(...) of white, black or a solid palette surface, or
                   .opacity(1).
  tooltip-material NSVisualEffectView's `.toolTip` material: AppKit's own near-opaque tooltip
                   bubble, not the shared glass.
  hover-window     a tooltip, hover card or hover preview window (a class named *Tooltip*,
                   *HoverCard*, *HoverPreview*, *Preview* or *Peek* that subclasses NSPanel or
                   NSWindow) whose file never makes the shared glass (`Glass.makeOverlayPanel`, or
                   `Glass.makeSurface(role)`, a SurfaceRole's).
                   Leo 2026-10-21: "WHERE IS THE GLASS EVERYWHERE, all these hover tooltips and
                   hover previews."
  popup-host       a native host of a menu, picker, popover or web popup that is not on the shared
                   glass: a panel or window class named for a menu, picker, popover, popup or the
                   palette, a NativePopupHost(panel:), an adoptPopupStyle(card:) or an NSPopover(),
                   whose own body builds no Glass.makeOverlayPanel(...) (or Glass.makeMenuPanel(...),
                   Glass.makeSurface(...)).
                   A host's own body is the panel class's braces (and its extensions in the file);
                   for a call, the braces of the type it sits in (and the panel class it hands
                   NativePopupHost(panel:), when the file declares it); glass elsewhere in the file,
                   or in a type nested in the host, does not count. A host whose glass another file
                   builds is listed in GLASS_FROM by its file and type, with the file and the type there
                   whose own body builds it; a host that is not a menu says why in NOT_POPUP_HOST
                   (also by file and type). An entry no host matches is stale and fails. (Leo 2026-10-21, "why is this not glassed and themed right", the
                   folder picker and the chat menu.)

  card-material    CardMaterial(...): the mostly opaque card fill (at least 90%) outside its
                   definition and the one place that hands it to pages.
  surface-window   a toast, sheet, dialog, card, banner, bubble or notice window (a class named so
                   that subclasses NSPanel or NSWindow) whose file builds no shared glass
                   (Glass.makeOverlayPanel, Glass.makePanel, OverlaySurfaceView, CardSurfaceView or
                   GlassPanelView). One whose glass another file builds is in SURFACE_GLASS_FROM.
  menu-hosting     in a file that builds a menu panel (Glass.makeMenuPanel), a plain NSHostingView or
                   NSHostingController: SwiftUI on a menu's glass is hosted in ThemedHostingView, whose
                   content draws the theme's inks fit to the glass from its first frame. A plain host
                   draws AppKit's label grays (Chief 2026-11-23: every SwiftUI control on menu glass).
  dense-fill       in a file that builds a floating surface's glass, a backgroundColor, fillColor or
                   .background(...) at 90% or more (withAlphaComponent, withAlpha, opacity): a
                   near-opaque veil laid over the glass reads as a solid card (cmux#22670 did this to
                   the sidebar's Updated card).

Hover cards (a file that hands a body to the app's one hover card window, `HoverCardBody(...)`, or
reports a card's lines, `HoverCardTextReporting`: the tab, link chip, sidebar workspace, group, pull
request and What's New cards). They show in `HoverCardPanel`, the bare themed glass, so a body draws
on that glass and nothing else:
  hover-own-window a body that builds its own window or material (NSPanel, NSPopover, NSWindow,
                   NSVisualEffectView, OverlaySurfaceView, makeOverlayPanel) instead of the one
                   glass hover card window.
  hover-body-fill  a body's backgroundColor / fillColor / .background(...) that is not glass-safe:
                   only Palette.hoverFill, clear, nil, or a color at an alpha under 0.6 (a pill's
                   tint), so no body lays a solid card over the panel's glass.

One stroke from the theme (rule R6; Leo 2026-11-21 on the tab hover card: "has a black border... no
bueno. no cohesiveness/theme synchronizing! bad."). A floating surface's edge is the theme's edge only:
the theme stroke (Palette.separator, CardMaterial's rim, ThemeTokens) or the shared material's rim
(Glass.makeOverlayPanel's GlassRimView / ThemeEdgeView):
  hard-edge        in a floating surface's file (one that builds glass, a hover card body, or a file
                   named for a popover, popup, preview, tooltip, hover card, peek, menu, picker, toast,
                   dialog, sheet, bubble, banner or notice), an edge drawn in a hard-coded color: a
                   layer's borderColor, the strokeColor of a layer named for a rim, edge, border,
                   outline or ring, or a SwiftUI .stroke / .strokeBorder / .border, set to NSColor.black
                   or .white, an NSColor(red:|white:|srgbRed:|calibrated*|device*|displayP3Red:)
                   literal, a CGColor(red:|gray:|srgbRed:) literal, CGColor.black/.white, Color.black/.white,
                   Color(red:|white:) or a #colorLiteral. A deliberate one says
                   `// one-material-allow: <reason>` on the line or in the comment block above it; those
                   are counted against EDGE_ALLOWED_MAX, a shrink-only pin.

Themed glass, never unthemed neutral gray (Leo 2026-12-19 on the Now Playing media card: "our media
player thingy is unthemed glass! this should've been warned/arguably blocked!"):
  unthemed-glass   a floating or card glass surface that drops the theme tint:
                   - disabling `takesThemeTint` (`takesThemeTint = false` or default `= false`);
                   - raw `NSGlassEffectView(`, `NSVisualEffectView(`, or SwiftUI `.glassEffect(` outside CmuxNextDesign's
                     glass builders (use `Glass.makeOverlayPanel` / `Glass.makeSurface` /
                     `CardSurfaceView`);
                   - painting a raw neutral gray veil from `.look(...).veil` instead of
                     `Palette.veil(of:)` (reading `.veil.alpha` alone is allowed);
                   - passing an unthemed neutral tone (`tone: .neutral` on `makeOverlayPanel`/
                     `OverlaySurfaceView`, or `tone: .neutralGlass(.dialog|.agentTag)`);
                   - constructing a `FloatingGlassStyle(...)` without `veilTakesThemeTint: true`.
                   A deliberate unthemed glass site says `// glass-unthemed-allow: <reason>` (or
                   `// glass-level-allow: <reason>` for a raw glass view) or is in ALLOWED below.

A hit passes when the file and rule are in ALLOWED below (with the reason the surface stays solid),
or the line, or the comment block right above it, says `// glass-opaque-allow: <reason>`. Reduce
Transparency's solid paths are the usual reason.

Usage: scripts/cmux-next/check-overlay-glass.py [repo-root]
"""

from __future__ import annotations

import bisect
import os
import re
import sys
import threading

SOURCES = "Packages/macOS/CmuxNext/Sources"
SKIP_DIRS = {"Resources"}

RULES: dict[str, re.Pattern[str]] = {
    "popup-surface": re.compile(r"\bPalette\.popupSurface\b|\bfillWithPopupSurface\(|\bopaqueOverlayFill\("),
    "elevated-fill": re.compile(
        r"(backgroundColor|fillColor|\.background\()[^\n]*\belevatedBackground\b(?!\.withAlphaComponent\(0\.[0-5])"
    ),
    "system-solid": re.compile(
        r"\b(NSColor)?\.(windowBackgroundColor|controlBackgroundColor|textBackgroundColor|underPageBackgroundColor)\b"
        r"(?!\.withAlphaComponent\(0\.[0-5])(?!\s*=)"
    ),
    "always-opaque": re.compile(r"\.alwaysOpaque\b"),
    "card-fill": re.compile(r"\bcardFill:\s*true\b"),
    "swiftui-solid": re.compile(
        r"\.background\(\s*(Color\.(white|black)|\.(white|black)|Color\(nsColor:\s*Palette\.(popupSurface|elevatedBackground|windowBackground)\))"
        r"|\.opacity\(1(\.0)?\)"
    ),
    "tooltip-material": re.compile(r"\.material\s*=\s*\.toolTip\b|\bMaterial\.toolTip\b"),
    "card-material": re.compile(r"\bCardMaterial\("),
}

# A floating surface's window that carries text: it must build the shared glass in its file.
_RULE_NEEDLES: dict[str, tuple[str, ...]] = {
    "popup-surface": ("popupSurface", "fillWithPopupSurface(", "opaqueOverlayFill("),
    "elevated-fill": ("elevatedBackground",),
    "system-solid": ("BackgroundColor",),
    "always-opaque": (".alwaysOpaque",),
    "card-fill": ("cardFill:",),
    "swiftui-solid": (".background(", ".opacity(1"),
    "tooltip-material": (".toolTip",),
    "card-material": ("CardMaterial(",),
}

SURFACE_WINDOW = re.compile(
    r"\bclass\s+\w*(Toast|Sheet|Dialog|Card|Banner|Bubble|Notice)\w*\s*:\s*(NSPanel|NSWindow)\b"
)
ANY_GLASS = re.compile(
    r"\bGlass\.make((Overlay|Menu)?Panel|Surface)\(|\b(OverlaySurfaceView|CardSurfaceView|GlassPanelView)\("
)
# A menu panel, and a plain SwiftUI host (a construction, a subclass or a stored type) in the same file.
MENU_PANEL = re.compile(r"\bmakeMenuPanel\(")
PLAIN_HOSTING = re.compile(r"\bNSHosting(View|Controller)\s*[(<]")
# A fill at 90% or more, in a file that builds a floating surface's glass.
DENSE_FILL = re.compile(
    r"(backgroundColor|fillColor|\.background\()[^\n]*"
    r"\b(withAlphaComponent|withAlpha|opacity)\(\s*(alpha:\s*)?(0?\.9\d*|1(\.0+)?)\s*\)"
)
# path -> (the file that builds its window's glass, why it lives there).
SURFACE_GLASS_FROM: dict[str, tuple[str, str]] = {
}
# A teammate's surfaces this check never flags (their call, not this check's): path -> whose and why.
# Lawrence R48 (CmuxNextDesignTokens/Windows/ThemeTokens+Surface.swift): the window's one surface
# background and the cards on it (Settings groups) are a tint over the window, never an opaque
# overlay fill; they are kept as they are.
TEAMMATE_SURFACES: dict[str, str] = {
    SOURCES + "/CmuxNextDesignTokens/Windows/ThemeTokens+Surface.swift": (
        "Lawrence R48: surfaceBackground, cardFill, legibilityScrim and capsuleScrim, the window's surface and its cards"
    ),
    SOURCES + "/CmuxNextSettingsWindow/Views/SettingsStyle.swift": (
        "Lawrence R48: the Settings group card, ThemeTokens.cardFill (a tint, never an opaque fill)"
    ),
}

# A file-level rule: a tooltip or hover window must make the shared glass somewhere in its file.
HOVER_WINDOW = re.compile(
    r"\bclass\s+\w*(Tooltip|ToolTip|HoverCard|HoverPreview|Preview|Peek)\w*\s*:\s*(NSPanel|NSWindow)\b"
)
SHARED_GLASS = re.compile(r"\bGlass\.make(OverlayPanel|Surface)\(")

# Hover card bodies (see the docstring), and the files that host them rather than draw one.
HOVER_BODY = re.compile(r"\bHoverCardBody\(|\bHoverCardTextReporting\b")
HOVER_HOSTS = {
    SOURCES + "/CmuxNextDesign/HoverCards/HoverCardPanel.swift",  # the one glass window itself
    SOURCES + "/CmuxNextDesign/HoverCards/HoverCardSource.swift",  # defines HoverCardBody
    SOURCES + "/CmuxNextDesign/HoverCards/HoverCardRow.swift",  # the shared rows and the gallery's glass
}
HOVER_RULES: dict[str, re.Pattern[str]] = {
    "hover-own-window": re.compile(
        r"\b(NSPanel|NSPopover|NSWindow|NSVisualEffectView|OverlaySurfaceView)\(|\bmakeOverlayPanel\("
    ),
}
HOVER_FILL = re.compile(r"\b(?:backgroundColor|fillColor)\s*=\s*(?P<rhs>[^\n]+)|\.background\((?P<call>[^\n]*)")
# One alternative of a fill (a ternary's branches are checked one by one), `.cgColor` dropped.
HOVER_SAFE = re.compile(
    r"^(Palette\.hoverFill|(NSColor)?\.clear|Color\.clear|nil|[\w.]+\.withAlphaComponent\(0?\.[0-5]\d*\))$"
)


def hover_fill_unsafe(line: str) -> bool:
    """A hover card body's fill that is not glass-safe (`hover-body-fill`)."""
    match = HOVER_FILL.search(line)
    if not match:
        return False
    rhs = (match.group("rhs") or match.group("call") or "").strip()
    rhs = re.sub(r"\)\s*$", "", rhs) if match.group("call") is not None else rhs
    rhs = rhs.replace(".cgColor", "").strip()
    if "?" in rhs:
        rhs = rhs.split("?", 1)[1]
    branches = [part.strip() for part in re.split(r"\s:\s|\?\?", rhs)]
    return any(not HOVER_SAFE.match(branch) for branch in branches if branch)


# Rule R6, one stroke from the theme (see the docstring).
FLOATING_FILE = re.compile(
    r"(Popover|Popup|Preview|Tooltip|ToolTip|HoverCard|Peek|Menu|Picker|Toast|Dialog|Sheet|Bubble|Banner|Notice)\w*\.swift$"
)
HARD_COLOR = (
    r"(?:NSColor\.(?:black|white)\b|(?<![\w.])\.(?:black|white)\b(?!\s*\()|"
    r"NSColor\(\s*(?:red|white|srgbRed|calibratedRed|calibratedWhite|deviceRed|deviceWhite|displayP3Red|genericGamma22White)\s*:|"
    r"CGColor\(\s*(?:red|gray|srgbRed|genericGrayGamma2_2Gray)\s*:|CGColor\.(?:black|white)\b|"
    r"Color\.(?:black|white)\b|Color\(\s*(?:red|white)\s*:|#colorLiteral)"
)
HARD_EDGE = re.compile(
    r"\bborderColor\s*=\s*[^\n]*" + HARD_COLOR
    + r"|\b\w*(?:rim|Rim|edge|Edge|border|Border|outline|Outline|ring|Ring)\w*\.strokeColor\s*=\s*[^\n]*" + HARD_COLOR
    + r"|\.(?:stroke|strokeBorder|border)\(\s*" + HARD_COLOR
)
EDGE_ESCAPE = re.compile(r"//\s*one-material-allow:\s*\S")
# The shrink-only count of `one-material-allow:` hard edges on floating surfaces (none today). Lower it when one
# goes; never raise it.
EDGE_ALLOWED_MAX = 0


def edge_escaped(lines: list[str], index: int) -> bool:
    """The line, or the comment block right above it, says `one-material-allow: <reason>`."""
    if EDGE_ESCAPE.search(lines[index]):
        return True
    above = index - 1
    while above >= 0 and COMMENT.match(lines[above]):
        if EDGE_ESCAPE.search(lines[above]):
            return True
        above -= 1
    return False


ESCAPE = re.compile(r"//\s*glass-opaque-allow:\s*\S")
UNTHEMED_ESCAPE = re.compile(r"//\s*glass-(?:unthemed|level)-allow:\s*\S")
COMMENT = re.compile(r"^\s*(//|\*|/\*)")

# Themed glass rule ([unthemed-glass], see docstring).
UNTHEMED_CARD = re.compile(r"\btakesThemeTint\b(?:\s*:\s*Bool)?\s*=\s*false\b")
RAW_GLASS_VIEW = re.compile(r"\b(?:NSGlassEffectView|NSVisualEffectView)\s*\(|\.\s*glassEffect\s*\(")
RAW_NEUTRAL_VEIL = re.compile(r"\.look\([^)]*\)\.veil\b(?!\.alpha\b)")
UNTHEMED_TONE = re.compile(
    r"\b(?:makeOverlayPanel|OverlaySurfaceView)\([^)]*\btone:\s*\.neutral\b(?!Glass\()"
    r"|\btone:\s*\.neutralGlass\(\s*\.(?:dialog|agentTag)\b"
)
FLOATING_STYLE_CALL = re.compile(r"\bFloatingGlassStyle\s*\(")
STYLE_TAKES_THEME = re.compile(r"\bveilTakesThemeTint\s*:\s*true\b")
RAW_GLASS_BUILDERS = {
    SOURCES + "/CmuxNextDesign/GlassPanelView.swift",
    SOURCES + "/CmuxNextDesign/Glass.swift",
    SOURCES + "/CmuxNextDesign/OverlaySurface.swift",
    SOURCES + "/CmuxNextDesign/WindowMaterialView.swift",
}


def unthemed_escaped(lines: list[str], index: int) -> bool:
    """The line, or the comment block right above it, says `glass-unthemed-allow: <reason>` (or `glass-level-allow:`)."""
    if UNTHEMED_ESCAPE.search(lines[index]):
        return True
    above = index - 1
    while above >= 0 and COMMENT.match(lines[above]):
        if UNTHEMED_ESCAPE.search(lines[above]):
            return True
        above -= 1
    return False


def unthemed_style_lines(stripped_lines: list[str]) -> list[int]:
    """0-based line indices of `FloatingGlassStyle(...)` calls missing `veilTakesThemeTint: true`."""
    joined = "\n".join(stripped_lines)
    if "FloatingGlassStyle" not in joined:
        return []
    starts: list[int] = [0]
    for line in stripped_lines:
        starts.append(starts[-1] + len(line) + 1)
    bad: list[int] = []
    for match in FLOATING_STYLE_CALL.finditer(joined):
        depth = 1
        pos = match.end()
        while pos < len(joined) and depth > 0:
            ch = joined[pos]
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
            pos += 1
        args = joined[match.end() : max(match.end(), pos - 1)]
        if not STYLE_TAKES_THEME.search(args):
            bad.append(bisect.bisect_right(starts, match.start()) - 1)
    return bad


P = SOURCES + "/"
# path (repo-relative) -> {rule -> why it stays solid}
ALLOWED: dict[str, dict[str, str]] = {
    # The definitions themselves.
    P + "CmuxNextDesign/Palette.swift": {"popup-surface": "defines the popup surface"},
    P + "CmuxNextDesign/PaletteDynamic.swift": {"popup-surface": "defines the popup surface"},
    P + "CmuxNextDesign/OverlayMaterial.swift": {
        "popup-surface": "defines opaqueOverlayFill",
    },
    P + "CmuxNextDesign/CardMaterial.swift": {"popup-surface": "defines the opt-in card fill"},
    # The card fill's own path (only `cardFill: true` reaches it, flagged at each caller) and the one
    # place that hands it to pages (check-glass-never-opaque.ts counts --cmux-card-tint near-opaque).
    P + "CmuxNextDesign/Windows/WebTheme.swift": {
        "popup-surface": "hands pages --cmux-popup-surface for their Reduce Transparency path",
        "card-material": "hands pages --cmux-card-tint; the web check counts it near-opaque on an overlay",
    },
    P + "CmuxNextDesign/Tooltip/TooltipSurface.swift": {
        "popup-surface": "the tooltip frost: the popup surface at the least alpha that keeps 4.5:1, over a blur",
    },
    # Reduce Transparency: the one place every surface is solid.
    P + "CmuxNextDesign/OverlaySurface.swift": {
        "popup-surface": "the .opaque material (Reduce Transparency), and fillWithPopupSurface's definition",
        "card-material": "the opt-in card fill's path; only makeOverlayPanel(cardFill: true) reaches it",
    },
    P + "CmuxNextDesign/ShortcutHintChipView.swift": {"popup-surface": "the chip's .opaque material path (Reduce Transparency)"},
    P + "CmuxNextDesign/CardSurfaceView.swift": {"elevated-fill": "Reduce Transparency's sidebar card"},
    # Not a floating surface: content and in-pane chrome that sits on its own page.
    P + "CmuxNextTerminal/TerminalCopyModeBadge.swift": {"elevated-fill": "an in-pane badge over terminal text that must stay readable"},
    P + "CmuxNextTerminal/TerminalStatusBanner.swift": {"elevated-fill": "an in-pane banner over terminal text that must stay readable"},
    P + "CmuxNextLayout/Views/DropOverlay/DropOverlayOutlineRenderer.swift": {
        "elevated-fill": "the drop target's label chip over the moving pane outline",
    },
    P + "CmuxNextSidebar/Views/DragLiftView.swift": {"elevated-fill": "the dragged row's lifted copy (85%), not a resting surface"},
    P + "CmuxNextTerminal/TextBox/TextBoxView.swift": {"system-solid": "an editable text box's field fill (85%)"},
    P + "CmuxNextLayout/Views/DockBackdropView.swift": {
        "dense-fill": "a dock column's backdrop: the person's docks background over the window color (R55), a pane, not an overlay",
    },
    # Pre-existing unthemed-glass exceptions (shrink-only baseline).
    P + "CmuxNextDesign/FloatingGlass/Palette+GlassText.swift": {
        "unthemed-glass": "defines Palette.veil(of:), reading style.look(isDark:).veil for neutral fallback",
    },
    P + "CmuxNextDesign/Dialog/CmuxDialogButtonLook.swift": {
        "unthemed-glass": "contrast reference math over FloatingGlassStyle.dialog; nothing paints it",
    },
    P + "CmuxNextDesign/FloatingGlass/SurfaceRole.swift": {
        "unthemed-glass": "group (tints with group color) and dialog (pre-existing neutral sheet veil; check-surface-roles.py pins the set)",
    },
    P + "CmuxNextDesign/FloatingGlass/FloatingGlassStyle.swift": {
        "unthemed-glass": "pre-existing neutral agentTag style",
    },
}


# A native host of a menu, picker, popover, popup or the palette.
POPUP_HOST = re.compile(
    r"\bclass\s+\w*(Menu|Picker|Popover|Popup|Palette)\w*\s*:\s*\w*(Panel|Window)\b"
    r"|\bNativePopupHost\(\s*panel:|\badoptPopupStyle\(\s*card:|\bNSPopover\(\s*\)"
)
GLASS_SURFACE = re.compile(r"\bGlass\.make(OverlayPanel|MenuPanel|Surface)\(")

# (path, host type) -> (the file and the type in it whose own body builds its glass, why it lives
# there). That type must build it: glass elsewhere in the file does not count. The host type is the
# popup class a line declares, else the type the call sits in ("" outside every type); another host
# in the same file is checked on its own.
GLASS_FROM: dict[tuple[str, str], tuple[str, str, str]] = {
    (P + "CmuxNextPalette/PalettePanel.swift", "PalettePanel"): (
        P + "CmuxNextPalette/PaletteContentView.swift",
        "PaletteContentView",
        "the palette's pages (the folder picker included) draw on PaletteContentView's glass",
    ),
    (P + "CmuxNextBrowser/UI/ExtensionsMenu/ExtensionsMenuPanel.swift", "ExtensionsMenuPanel"): (
        P + "CmuxNextBrowser/UI/ExtensionsMenu/ExtensionsMenuCardView.swift",
        "ExtensionsMenuCardView",
        "the Extensions bubble's card is ExtensionsMenuCardView's glass",
    ),
    (P + "CmuxNextBrowser/UI/ExtensionsMenu/ExtensionsMenuController.swift", "ExtensionsMenuController"): (
        P + "CmuxNextBrowser/UI/ExtensionsMenu/ExtensionsMenuCardView.swift",
        "ExtensionsMenuCardView",
        "adopts ExtensionsMenuCardView's glass as its popup card",
    ),
    (P + "CmuxNextBrowser/PageInfo/UI/PageInfoController.swift", "PageInfoController"): (
        P + "CmuxNextBrowser/PageInfo/UI/PageInfoPanel.swift",
        "PageInfoCardView",
        "adopts PageInfoPanel.swift's glass card, PageInfoCardView",
    ),
}

# (path, host type) -> why it hosts no menu of its own.
NOT_POPUP_HOST: dict[tuple[str, str], str] = {
    (P + "CmuxNextDesign/PopupStyle.swift", "NSPanel"): "defines adoptPopupStyle(card:); each caller brings its glass",
    (P + "CmuxNextDesign/Overlay/NativePopupHost.swift", "NativePopupPanel"): (
        "the shared host's panel; each caller brings its glass"
    ),
    (P + "CmuxNextPopups/BrowserPopupWindow.swift", "BrowserPopupWindow"): (
        "a site's window.open popup: a browser window, not a menu"
    ),
    (P + "CmuxNextServer/ServerPage/ServerPanelPopover.swift", "ServerPanelPopover"): (
        "the menu bar status item's system NSPopover (the system's own glass), outside any themed window"
    ),
}


# A type's declaration: its name, up to where its body's `{` may follow (`class func` is not one).
TYPE_DECL = re.compile(
    r"\b(?:class|struct|enum|actor|extension|protocol)\s+(?P<name>[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*)"
    r"\s*(?:<[^{]*?>)?\s*(?=[:{]|where\b|$)"
)
BLOCK_TOKEN = re.compile(TYPE_DECL.pattern + r"|(?P<open>\{)|(?P<close>\})")
POPUP_CLASS = re.compile(r"\bclass\s+(?P<name>\w*(?:Menu|Picker|Popover|Popup|Palette)\w*)\s*:\s*\w*(?:Panel|Window)\b")
RAW_OPEN = re.compile(r'(#+)"')
HOSTED_PANEL = re.compile(r"\bNativePopupHost\(\s*panel:\s*(?P<name>[A-Za-z_][\w.]*)\(")


def skip_interpolation(text: str, index: int, out: list[str]) -> int:
    """The index just past a string interpolation's closing `)`, from just after its `\\(`. Its code is
    string text here: only its newlines are kept, and a string inside it is skipped whole."""
    depth = 1
    while index < len(text) and depth:
        char = text[index]
        if char == "\n":
            out.append(char)
        elif char == '"':
            index += 1
            while index < len(text) and text[index] not in '"\n':
                index += 2 if text[index] == "\\" else 1
        elif char == "(":
            depth += 1
        elif char == ")":
            depth -= 1
        index += 1
    return index


_CODE_TOK = re.compile(r'//|/\*|#*"')
_BLOCK_TOK = re.compile(r"/\*|\*/")
_PLAIN_STR_TOK = re.compile(r'["\\\n]')


def _code_lines_text(text: str) -> list[str]:
    """`text` split into lines, without comments or string literal contents (each closed literal becomes `""`)."""
    if "//" not in text and "/*" not in text and '"' not in text:
        return text.split("\n")
    out: list[str] = []
    last = 0
    index, end = 0, len(text)
    while index < end:
        m = _CODE_TOK.search(text, index)
        if m is None:
            break
        pos = m.start()
        tok = m.group(0)
        if pos > last:
            out.append(text[last:pos])
        if tok == "//":
            newline = text.find("\n", pos + 2)
            last = index = end if newline < 0 else newline
        elif tok == "/*":
            depth, j = 1, pos + 2
            while depth:
                bm = _BLOCK_TOK.search(text, j)
                if bm is None:
                    j = end
                    break
                depth += 1 if bm.group(0) == "/*" else -1
                j = bm.end()
            nl_count = text.count("\n", pos + 2, j)
            if nl_count:
                out.append("\n" * nl_count)
            last = index = j
        else:
            hashes = len(tok) - 1
            start_q = pos + hashes
            multi = text.startswith('"""', start_q)
            quote = ('"""' if multi else '"') + "#" * hashes
            escape = "\\" + "#" * hashes
            index = start_q + (3 if multi else 1)
            if hashes == 0 and not multi:
                while index < end:
                    sm = _PLAIN_STR_TOK.search(text, index)
                    if sm is None:
                        index = end
                        break
                    ch = sm.group(0)
                    if ch == '"':
                        out.append('""')
                        index = sm.end()
                        break
                    if ch == "\n":
                        index = sm.start()
                        break
                    k = sm.end()
                    if text.startswith("(", k):
                        index = skip_interpolation(text, k + 1, out)
                    elif k < end and text[k] != "\n":
                        index = k + 1
                    else:
                        index = k
                last = index
            else:
                esc_interp = escape + "("
                esc_len = len(escape)
                quote_len = len(quote)
                while index < end:
                    ch = text[index]
                    if ch == "\n":
                        out.append(ch)
                        if not multi:
                            index += 1
                            break
                        index += 1
                    elif text.startswith(esc_interp, index):
                        index = skip_interpolation(text, index + esc_len + 1, out)
                    elif text.startswith(escape, index) and index + esc_len < end and text[index + esc_len] != "\n":
                        index += esc_len + 1
                    elif text.startswith(quote, index):
                        out.append('""')
                        index += quote_len
                        break
                    else:
                        index += 1
                last = index
    if last == 0:
        return text.split("\n")
    if last < end:
        out.append(text[last:])
    return "".join(out).split("\n")


def code_lines(path: str) -> list[str]:
    """The file's lines, one per source line, without comments (`//`, and `/* */` anywhere, nested
    as Swift nests them) or the text of string literals, raw (`#"…"#`) ones too (each becomes `""`)."""
    with open(path, encoding="utf-8", errors="replace") as handle:
        return _code_lines_text(handle.read())


class Blocks:
    """The file's brace blocks, each the body of a type (by name) or not, and which are open where."""

    def __init__(self, lines: list[str]) -> None:
        self.names: list[str | None] = []  # block id -> the type (by its path) it is the body of, or None
        self.line_starts: list[tuple[int, ...]] = []  # the blocks open at each line's start
        self.line_events: list[list[tuple[int, tuple[int, ...]]]] = []  # (column, blocks open after it)
        stack: list[int] = []
        pending: str | None = None
        for line in lines:
            self.line_starts.append(tuple(stack))
            events: list[tuple[int, tuple[int, ...]]] = []
            for token in BLOCK_TOKEN.finditer(line):
                if token.group("name"):
                    pending = token.group("name")
                    continue
                if token.group("open"):
                    # A nested type is named by its path (Outer.Inner); an extension names its own.
                    outer = next((self.names[block] for block in reversed(stack) if self.names[block]), None)
                    if pending and outer and "." not in pending:
                        pending = f"{outer}.{pending}"
                    self.names.append(pending)
                    stack.append(len(self.names) - 1)
                    pending = None
                elif stack:
                    stack.pop()
                events.append((token.start(), tuple(stack)))
            self.line_events.append(events)

    def open_at(self, index: int, column: int) -> tuple[int, ...]:
        """The blocks around a position, outermost first."""
        open_blocks = self.line_starts[index]
        for at, after in self.line_events[index]:
            if at >= column:
                break
            open_blocks = after
        return open_blocks

    def bodies(self, name: str) -> set[int]:
        """The blocks that are a type's body: its declaration's and its extensions' in the file."""
        return {block for block, owner in enumerate(self.names) if owner == name}

    def resolve(self, index: int, column: int, name: str) -> set[int]:
        """The bodies of the type `name` names at a position: a type nested in an enclosing type
        first, innermost out, then a top-level one."""
        scopes = [self.names[block] for block in reversed(self.open_at(index, column)) if self.names[block]]
        for scope in scopes:
            if found := self.bodies(f"{scope}.{name}"):
                return found
        return self.bodies(name)

    def owner(self, index: int, column: int) -> int | None:
        """The innermost type body around a position (None: outside every type)."""
        named = [block for block in self.open_at(index, column) if self.names[block] is not None]
        return named[-1] if named else None


def glass_in(lines: list[str], blocks: Blocks, owners: set[int] | None) -> bool:
    """A Glass.make(Overlay|Menu)Panel call whose innermost type is one of `owners` (None: a call
    outside every type). A call in a type nested inside an owner is that nested type's, not the
    owner's."""
    for index, line in enumerate(lines):
        for glass in GLASS_SURFACE.finditer(line):
            owner = blocks.owner(index, glass.start())
            if (owner is None) if owners is None else (owner in owners):
                return True
    return False


def type_builds_glass(path: str, name: str) -> bool:
    """The type `name` in the file at `path` builds the glass in its own body."""
    if not os.path.exists(path):
        return False
    lines = code_lines(path)
    blocks = Blocks(lines)
    owners = blocks.bodies(name)
    return bool(owners) and glass_in(lines, blocks, owners)


def declaration(lines: list[str], index: int) -> str:
    """Line `index` and the next two, so a class declaration that wraps after its `:` reads whole."""
    return "\n".join(lines[index : index + 3])


def host_type(lines: list[str], blocks: Blocks, index: int, column: int) -> str:
    """The popup host's type: the popup class declared at `column`, else the type the call sits in
    ("" outside every type)."""
    owner = blocks.owner(index, column)
    declared = POPUP_CLASS.match(declaration(lines, index), column)
    if declared:
        return declared.group("name") if owner is None else f"{blocks.names[owner]}.{declared.group('name')}"
    return "" if owner is None else str(blocks.names[owner])


def host_has_glass(lines: list[str], blocks: Blocks, index: int, column: int) -> bool:
    """The popup host on line `index` builds a Glass.make(Overlay|Menu)Panel in its own body.

    A host's own body is its panel class's braces (and its extensions'). For a call, it is the
    type the call sits in, plus the panel class it hands NativePopupHost(panel:) when the file
    declares it; a call outside every type owns the code outside every type. A type nested in the
    host is not the host: its glass does not count.
    """
    line = lines[index]
    declared = POPUP_CLASS.match(declaration(lines, index), column)
    if declared:
        return glass_in(lines, blocks, blocks.resolve(index, column, declared.group("name")))
    # The call's argument may wrap onto the next lines.
    hosted = HOSTED_PANEL.match("\n".join([line[column:], *lines[index + 1 : index + 4]]))
    panel = blocks.resolve(index, column, hosted.group("name")) if hosted else set()
    if panel and glass_in(lines, blocks, panel):
        return True
    owner = blocks.owner(index, column)
    if owner is None:
        return glass_in(lines, blocks, None)
    return glass_in(lines, blocks, blocks.bodies(str(blocks.names[owner])))


def _may_have_popup_host(raw: str) -> bool:
    return (
        "NativePopupHost" in raw
        or "adoptPopupStyle" in raw
        or "NSPopover" in raw
        or ("class" in raw and ("Panel" in raw or "Window" in raw))
    )


def _popup_host_findings_for(root: str, rel: str, raw: str) -> tuple[list[str], set[tuple[str, str]]]:
    findings: list[str] = []
    seen: set[tuple[str, str]] = set()
    if not _may_have_popup_host(raw):
        return findings, seen
    lines = _code_lines_text(raw)
    # A host call may wrap after its `(`: match the whole file, then find each hit's line.
    text = "\n".join(lines)
    starts = [0]
    for line in lines[:-1]:
        starts.append(starts[-1] + len(line) + 1)
    hits = []
    for hit in POPUP_HOST.finditer(text):
        index = bisect.bisect_right(starts, hit.start()) - 1
        hits.append((index, hit.start() - starts[index]))
    if not hits:
        return findings, seen
    blocks = Blocks(lines)
    for index, column in hits:
        key = (rel, host_type(lines, blocks, index, column))
        seen.add(key)
        if key in NOT_POPUP_HOST:
            continue
        source = GLASS_FROM.get(key)
        if source and type_builds_glass(os.path.join(root, source[0]), source[1]):
            continue
        if host_has_glass(lines, blocks, index, column):
            continue
        where = (
            f" (GLASS_FROM names {source[1]} in {source[0]}, whose own body builds no Glass.makeOverlayPanel)"
            if source
            else ""
        )
        findings.append(f"{rel}:{index + 1}: [popup-host] {lines[index].strip()}{where}")
    return findings, seen


def scan_popup_hosts(
    root: str,
    _raw_cache: dict[str, str] | None = None,
    _precomputed: tuple[list[str], set[tuple[str, str]]] | None = None,
) -> list[str]:
    """Every native popup host whose own body is not on the shared glass, and every stale entry."""
    if _precomputed is not None:
        findings, seen = list(_precomputed[0]), set(_precomputed[1])
    else:
        findings = []
        seen = set()
        base = os.path.join(root, SOURCES)
        for path, _, rel in _scandir_swift_sources(base, f"{SOURCES.rstrip('/')}/"):
            if True:
                raw = _raw_cache.get(path) if _raw_cache is not None else None
                if raw is None:
                    with open(path, encoding="utf-8", errors="replace") as handle:
                        raw = handle.read()
                file_findings, file_seen = _popup_host_findings_for(root, rel, raw)
                findings.extend(file_findings)
                seen.update(file_seen)
    # A renamed or deleted file's entry is stale too. A test fixture's root (one without this
    # script) holds only the files it tests, so there only an entry whose file is present counts.
    whole_repo = os.path.exists(os.path.join(root, "scripts/cmux-next/check-overlay-glass.py"))
    for rel, host in sorted({*GLASS_FROM, *NOT_POPUP_HOST} - seen):
        if not whole_repo and not os.path.exists(os.path.join(root, rel)):
            continue
        findings.append(
            f"{rel}:1: [popup-host] stale allowance: no popup host {host or '(top level)'} here; remove it"
        )
    return findings


def _scandir_swift_sources(base: str, init_prefix: str) -> list[tuple[str, str, str]]:
    if not os.path.isdir(base):
        return []
    work: list[tuple[str, str, str]] = []
    stack = [(base, init_prefix)]
    while stack:
        cur, rel_prefix = stack.pop()
        subdirs: list[tuple[str, str]] = []
        swifts: list[tuple[str, str, str]] = []
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            if name not in SKIP_DIRS:
                                subdirs.append((entry.path, f"{rel_prefix}{name}/"))
                            continue
                    except OSError:
                        continue
                    if name.endswith(".swift"):
                        swifts.append((entry.path, name, f"{rel_prefix}{name}"))
        except OSError:
            continue
        if swifts:
            swifts.sort(key=lambda item: item[1])
            work.extend(swifts)
        if subdirs:
            subdirs.sort(key=lambda item: item[1], reverse=True)
            stack.extend(subdirs)
    return work


def _scan_overlay_chunk(
    task: tuple[str, list[tuple[str, str, str]]],
) -> tuple[list[str], set[tuple[str, str]], list[str], list[str], set[tuple[str, str]]]:
    root, items = task
    findings: list[str] = []
    used: set[tuple[str, str]] = set()
    edge_allowed: list[str] = []
    popup_findings: list[str] = []
    popup_seen: set[tuple[str, str]] = set()
    for path, name, rel in items:
        with open(path, encoding="utf-8", errors="replace") as handle:
            raw = handle.read()
        if _may_have_popup_host(raw):
            pf, ps = _popup_host_findings_for(root, rel, raw)
            popup_findings.extend(pf)
            popup_seen.update(ps)
        if rel in TEAMMATE_SURFACES:
            continue
        has_glass_word = "Glass." in raw or "SurfaceView(" in raw or "GlassPanelView(" in raw or "makeMenuPanel(" in raw
        has_window_class = "class" in raw and ("NSPanel" in raw or "NSWindow" in raw)
        has_hover_body = rel not in HOVER_HOSTS and ("HoverCardBody(" in raw or "HoverCardTextReporting" in raw)
        has_floating_name = bool(FLOATING_FILE.search(name))
        has_floating_style = "FloatingGlassStyle" in raw
        active_rules = [
            (r, p)
            for r, p in RULES.items()
            if any(n in raw for n in _RULE_NEEDLES[r]) and p.search(raw)
        ]
        check_unthemed_card = "takesThemeTint" in raw and bool(UNTHEMED_CARD.search(raw))
        check_raw_glass = rel not in RAW_GLASS_BUILDERS and (
            ("NSGlassEffectView" in raw or "NSVisualEffectView" in raw or "glassEffect" in raw) and bool(RAW_GLASS_VIEW.search(raw))
        )
        check_raw_veil = ".veil" in raw and bool(RAW_NEUTRAL_VEIL.search(raw))
        check_unthemed_tone = "tone:" in raw and bool(UNTHEMED_TONE.search(raw))
        check_any_unthemed = check_unthemed_card or check_raw_glass or check_raw_veil or check_unthemed_tone
        if (
            not has_glass_word
            and not has_window_class
            and not has_hover_body
            and not has_floating_name
            and not has_floating_style
            and not active_rules
            and not check_any_unthemed
        ):
            continue
        lines = raw.split("\n")
        allowed = ALLOWED.get(rel, {})
        code_only = [line.split("//", 1)[0] for line in lines if not COMMENT.match(line)] if has_glass_word else []
        makes_glass = bool(code_only) and any(SHARED_GLASS.search(code) for code in code_only)
        builds_glass = bool(code_only) and any(ANY_GLASS.search(code) for code in code_only)
        builds_menu = bool(code_only) and "makeMenuPanel(" in raw and any(MENU_PANEL.search(code) for code in code_only)
        glass_from = SURFACE_GLASS_FROM.get(rel)
        glass_elsewhere = bool(glass_from) and file_builds_glass(os.path.join(root, glass_from[0]))
        hover = has_hover_body and bool(HOVER_BODY.search(raw))
        floating = builds_glass or hover or has_floating_name
        check_surface = has_window_class and not builds_glass and not glass_elsewhere and bool(SURFACE_WINDOW.search(raw))
        check_hover_win = has_window_class and not makes_glass and bool(HOVER_WINDOW.search(raw))
        check_hard_edge = floating and bool(HARD_EDGE.search(raw))
        check_dense = builds_glass and bool(DENSE_FILL.search(raw))
        check_menu_host = builds_menu and "NSHosting" in raw and bool(PLAIN_HOSTING.search(raw))
        if (
            check_surface
            or check_hover_win
            or check_hard_edge
            or hover
            or active_rules
            or check_dense
            or check_menu_host
            or check_any_unthemed
        ):
            for index, line in enumerate(lines):
                if COMMENT.match(line):
                    continue
                code = line.split("//", 1)[0]
                if check_surface and SURFACE_WINDOW.search(code):
                    if "surface-window" in allowed:
                        used.add((rel, "surface-window"))
                    elif not escaped(lines, index):
                        where = f" (SURFACE_GLASS_FROM names {glass_from[0]}, which builds no glass)" if glass_from else ""
                        findings.append(f"{rel}:{index + 1}: [surface-window] {line.strip()}{where}")
                if check_hover_win and HOVER_WINDOW.search(code):
                    if "hover-window" in allowed:
                        used.add((rel, "hover-window"))
                    elif not escaped(lines, index):
                        findings.append(f"{rel}:{index + 1}: [hover-window] {line.strip()}")
                if check_hard_edge and HARD_EDGE.search(code):
                    if edge_escaped(lines, index):
                        edge_allowed.append(f"{rel}:{index + 1}")
                    else:
                        findings.append(f"{rel}:{index + 1}: [hard-edge] {line.strip()}")
                if hover:
                    hits = [rule for rule, pattern in HOVER_RULES.items() if pattern.search(code)]
                    if hover_fill_unsafe(code):
                        hits.append("hover-body-fill")
                    for rule in hits:
                        if rule in allowed:
                            used.add((rel, rule))
                        elif not escaped(lines, index):
                            findings.append(f"{rel}:{index + 1}: [{rule}] {line.strip()}")
                hits = [rule for rule, pattern in active_rules if pattern.search(code)]
                if check_dense and DENSE_FILL.search(code):
                    hits.append("dense-fill")
                if check_menu_host and PLAIN_HOSTING.search(code):
                    hits.append("menu-hosting")
                unthemed = check_any_unthemed and (
                    (check_unthemed_card and bool(UNTHEMED_CARD.search(code)))
                    or (check_raw_glass and bool(RAW_GLASS_VIEW.search(code)))
                    or (check_raw_veil and bool(RAW_NEUTRAL_VEIL.search(code)))
                    or (check_unthemed_tone and bool(UNTHEMED_TONE.search(code)))
                )
                if unthemed:
                    if "unthemed-glass" in allowed:
                        used.add((rel, "unthemed-glass"))
                    elif not unthemed_escaped(lines, index):
                        findings.append(f"{rel}:{index + 1}: [unthemed-glass] {line.strip()}")
                for rule in hits:
                    if rule in allowed:
                        used.add((rel, rule))
                        continue
                    if escaped(lines, index):
                        continue
                    findings.append(f"{rel}:{index + 1}: [{rule}] {line.strip()}")
        if has_floating_style:
            for index in unthemed_style_lines(_code_lines_text(raw)):
                if "unthemed-glass" in allowed:
                    used.add((rel, "unthemed-glass"))
                elif not unthemed_escaped(lines, index):
                    findings.append(f"{rel}:{index + 1}: [unthemed-glass] {lines[index].strip()}")
    return findings, used, edge_allowed, popup_findings, popup_seen


def scan(root: str) -> list[str]:
    findings: list[str] = []
    used: set[tuple[str, str]] = set()
    edge_allowed: list[str] = []
    popup_findings: list[str] = []
    popup_seen: set[tuple[str, str]] = set()
    base = os.path.join(root, SOURCES)
    work = _scandir_swift_sources(base, f"{SOURCES.rstrip('/')}/")
    workers = min(os.cpu_count() or 1, 8)
    if (
        len(work) >= 256
        and workers >= 2
        and threading.active_count() == 1
        and getattr(sys.modules.get(__name__), "_scan_overlay_chunk", None) is _scan_overlay_chunk
    ):
        try:
            import multiprocessing
            from concurrent.futures import ProcessPoolExecutor

            chunk_size = max(128, (len(work) + workers * 2 - 1) // (workers * 2))
            chunks = [(root, work[i:i + chunk_size]) for i in range(0, len(work), chunk_size)]
            with ProcessPoolExecutor(workers, mp_context=multiprocessing.get_context("fork")) as pool:
                for f_chunk, u_chunk, e_chunk, pf_chunk, ps_chunk in pool.map(_scan_overlay_chunk, chunks):
                    findings.extend(f_chunk)
                    used.update(u_chunk)
                    edge_allowed.extend(e_chunk)
                    popup_findings.extend(pf_chunk)
                    popup_seen.update(ps_chunk)
            work = []
        except (OSError, ValueError):
            pass
    if work:
        f_chunk, u_chunk, e_chunk, pf_chunk, ps_chunk = _scan_overlay_chunk((root, work))
        findings.extend(f_chunk)
        used.update(u_chunk)
        edge_allowed.extend(e_chunk)
        popup_findings.extend(pf_chunk)
        popup_seen.update(ps_chunk)
    # The allowed hard edges only shrink: more than the pin fails; fewer in the whole repo asks for a lower pin.
    whole = os.path.exists(os.path.join(root, "scripts/cmux-next/check-overlay-glass.py"))
    if len(edge_allowed) > EDGE_ALLOWED_MAX:
        findings.append(
            f"{SOURCES}:1: [hard-edge] {len(edge_allowed)} `one-material-allow:` hard edges, more than EDGE_ALLOWED_MAX"
            f" ({EDGE_ALLOWED_MAX}): draw the edge in the theme's stroke instead ({', '.join(edge_allowed)})"
        )
    elif whole and len(edge_allowed) < EDGE_ALLOWED_MAX:
        findings.append(
            f"{SOURCES}:1: [hard-edge] stale pin: {len(edge_allowed)} allowed hard edges, below EDGE_ALLOWED_MAX"
            f" ({EDGE_ALLOWED_MAX}); lower it in scripts/cmux-next/check-overlay-glass.py"
        )
    # An allowance with nothing left to allow is stale: drop it, so it cannot cover a new fill.
    for rel, rules in sorted(ALLOWED.items()):
        for rule in sorted(rules):
            if (rel, rule) not in used and os.path.exists(os.path.join(root, rel)):
                findings.append(f"{rel}:1: [{rule}] stale allowance: the file no longer matches; remove it from ALLOWED")
    # A mapped window whose file no longer declares one, or a teammate's surface whose file is gone
    # (in the whole repo), is stale too.
    whole_repo = os.path.exists(os.path.join(root, "scripts/cmux-next/check-overlay-glass.py"))
    for rel in sorted(SURFACE_GLASS_FROM):
        path = os.path.join(root, rel)
        if not os.path.exists(path):
            if whole_repo:
                findings.append(f"{rel}:1: [surface-window] stale allowance: no such file; remove it from SURFACE_GLASS_FROM")
            continue
        if not any(SURFACE_WINDOW.search(line) for line in code_lines(path)):
            findings.append(f"{rel}:1: [surface-window] stale allowance: no surface window here; remove it from SURFACE_GLASS_FROM")
    for rel in sorted(TEAMMATE_SURFACES):
        if whole_repo and not os.path.exists(os.path.join(root, rel)):
            findings.append(f"{rel}:1: [teammate] stale allowance: no such file; remove it from TEAMMATE_SURFACES")
    return findings + scan_popup_hosts(root, _precomputed=(popup_findings, popup_seen))


def file_builds_glass(path: str) -> bool:
    """The file at `path` builds a shared glass surface (any of ANY_GLASS) outside comments and strings."""
    return os.path.exists(path) and any(ANY_GLASS.search(line) for line in code_lines(path))


def escaped(lines: list[str], index: int) -> bool:
    """The line, or the comment block right above it, says `glass-opaque-allow: <reason>`."""
    if ESCAPE.search(lines[index]):
        return True
    above = index - 1
    while above >= 0 and COMMENT.match(lines[above]):
        if ESCAPE.search(lines[above]):
            return True
        above -= 1
    return False


def main() -> int:
    root = sys.argv[1] if len(sys.argv) > 1 else os.getcwd()
    findings = scan(root)
    if findings:
        print("check-overlay-glass: a floating surface is solid instead of the shared glass.")
        print('  The rule: "Glass, never opaque" (Leo; 2026-10-21: "STOP DOING SOLID. WE HAVE GLASS, SO JUST')
        print('  USE GLASS."). Popovers, cards, menus, toasts and sheets are glass: legibility comes from the')
        print("  blur, tint and contrast inside the glass, never an opaque or near-opaque fill. Reduce")
        print("  Transparency is the only opaque fallback, and OverlayMaterial.opaque draws it for you.")
        print("  Use Glass.makeSurface(role) or Glass.makeOverlayPanel, the tooltip glass or CardSurfaceView.")
        print("  A surface that must stay")
        print("  solid is allowlisted with a written reason: `// glass-opaque-allow: <reason>`, or an ALLOWED")
        print("  entry in this script (design/overlay-surfaces.md in leo-workspace has the policy).")
        print("  [popup-host]: a menu, picker, popover or web popup host builds its surface with")
        print("  Glass.makeOverlayPanel in its own body, or names the file that does in GLASS_FROM.")
        print("  [hard-edge]: a floating surface's edge is the theme's stroke (Palette.separator, CardMaterial's")
        print("  rim) or the shared material's rim, never a black, white or literal color (rule R6).")
        print("  [menu-hosting]: SwiftUI on a menu panel is hosted in ThemedHostingView, not NSHostingView.")
        print("  [unthemed-glass]: glass surfaces take the theme tint (CardSurfaceView, Glass.makeOverlayPanel,")
        print("  Palette.veil(of:), FloatingGlassStyle(..., veilTakesThemeTint: true)); never unthemed neutral")
        print("  glass or raw NSGlassEffectView/.glassEffect without `// glass-unthemed-allow: <reason>`.")
        for finding in findings:
            print(finding)
        return 1
    print("check-overlay-glass: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
