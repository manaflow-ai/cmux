# Browser chrome: toolbar, omnibar, suggestions and Page Info

The browser pane's chrome in React, over the native page engine: the toolbar strip, the omnibar
with its page-info chip and bookmark star, the suggestion card under the bar, and the Page Info
bubble the chip opens. The components draw props and report commands; the host (the native
BrowserChromeView today) owns the tab state, the omnibox state machine, focus and the popups'
windows.

- `webviews/src/browser-chrome/ui/BrowserToolbar.tsx` (toolbar strip, omnibar, chip, star,
  extension and trailing buttons, progress line), `toolbarModel.ts` (metrics, commands, layout and
  chip rules), `SuggestionDropdown.tsx` (suggestion card), `browserChrome.css`.
- The Page Info bubble is AppKit, not React (`plans/cmux-next/language-layers.md`: a bubble on a
  native control is native chrome): `CmuxNextBrowser/PageInfo/UI/PageInfoPages*.swift` (the pages),
  `PageInfoRowView`, `PageInfoHeaderView`, `PageInfoToggle`, `PageInfoController` (state, keys, the
  popup). The windows the bubble opens are React, in `webviews/src/browser-chrome/page-info/`:
  `model.ts` (the site, permission kinds, defaults and icons),
  `SiteSettingsWindow.tsx`, `SiteDataWindow.tsx`, `CertificateViewer.tsx` (with `certificate.ts`,
  the viewer's words), `windows.ts` (their wire), `pageInfoWindows.css`.
- Strings: `Localizable.xcstrings` next to each, copied with every locale from the native
  `CmuxNextBrowser/Resources/Localizable.xcstrings` (toolbar) and `PageInfo.xcstrings` (Page Info,
  chip); `scripts/pages/gen-strings.mjs` writes `generated/strings.json`.
- Gallery: `browser-chrome.toolbar`, `browser-chrome.suggestions`,
  `browser-chrome.page-info.site-settings`, `.site-data`, `.certificate` (area Browser chrome,
  Experimental until the React chrome ships). Each has a Look option.
- The Import Cookies card (its own section below): native AppKit, no gallery entry.

The native sources these match: `UI/OmnibarStyle.swift`, `OmnibarMetrics.swift`,
`BrowserToolbarLayout.swift`, `BrowserToolbarButton.swift`, `BrowserToolbarPolicy.swift`,
`ChromeButtons.swift`, `BookmarkStarButton.swift`, `ExtensionActionToolbar.swift`,
`ProgressLineView.swift`, `OmniboxSuggestionPanel.swift`, `SuggestionRowView.swift`, and
`PageInfo/UI/*`, `PageInfo/Model/*`, `PageInfoStrings*.swift`.

## Parts

Left to right in the toolbar row:

1. **Back, Forward, Reload.** Reload is Stop while the page loads. Right-click on Back or
   Forward asks for the history menu (`navigationMenu`). No tooltips: the icon says it.
2. **Omnibar.** The page-info chip, the address text, the bookmark star.
   - The chip: the page's security icon (secure pages show the tune icon, not a lock), plus a
     label for Not secure, Dangerous, File and cmux pages, or an extension or search engine
     keyword. Danger tone (certificate error, dangerous site) draws icon and label in the theme's
     red. It opens Page Info; it does nothing while the user types or the bar is empty.
   - The address: the compact URL with the host at full strength and the rest dimmed; while
     editing, the full address in one color.
   - The star: hollow (not bookmarked), filled (bookmarked), absent on pages that cannot be
     bookmarked.
3. **Pinned extension actions** (each the extension's icon and badge), then the Extensions
   button. Shown on Chromium tabs only.
4. **Trailing buttons**, only the pinned ones with something to show, in catalog order: Media,
   Zoom, Bookmarks, Downloads, Design Mode, Theme, DevTools, Profile, then More (always). Profile
   is pinned by default and draws the tab's profile as its avatar (its letter or icon on its
   color); a press opens the profile menu. The profile is never inside the address bar.
   An incognito tab's button is the incognito disc: the incognito glyph on the primary-text
   plate (dark on a light theme), never the plain person glyph; its menu's header names
   Incognito and when its data goes. Every header has its reason line, the built-in default's
   too ("Default for all workspaces"). (cmuxterm-hq RFD 0125, D1 and D2.)
   The profile menu is a flat list (`BrowserProfileMenuStyle.list`). Behind the default-off
   experiment Browser Profile Card it opens as Helium's and Chrome's (`.card`): a card with
   the profile's large avatar, its name and why the tab has it; one quiet "Signed in as …" row
   (Accounts) while signed in to cmux; the other profiles, each with its avatar; New Browser
   Profile, New Incognito Window, Manage Browser Profiles; Customize Profile (the profile's own
   rows); Import from Browser and the Web Store. The cmux account itself stays in the sidebar's
   profile control.
5. **Progress line**, 2 pt, at the row's bottom edge, the focus ring gray at 80%.

The suggestion card hangs from the bar. Page Info is a popup anchored at the chip.

## Metrics (Standard density, pt)

| part | value | native source |
| --- | --- | --- |
| bar height, suggestion row height | 28 | `OmnibarMetrics.barHeight` |
| toolbar button | 28 square, icon 20, hover radius 8 | `buttonSize`, `toolbarIconSize`, `buttonCornerRadius` |
| between buttons | 3 | `basePadding` |
| Reload to bar, bar to extensions | 6 | `barMargin` |
| toolbar side inset | 2 | `paneChromeInset` (pill top) |
| gap under the row | 2 | `chromeGap` |
| bar radius | 8 | `Metrics.cornerRadius` |
| chip | 24 square (bar less 2 each side), 2 from the bar's start, radius 6, glyph 16 | `chipSize`, `chipLeading`, `chipCornerRadius` |
| chip label | 2 after the glyph, 6 before the chip end, 14 text | `PageInfoChipButton.layout` |
| address text | 14, 5 after the chip, 8 before the end | `textLeading`, `trailingPadding` |
| star | 20 box, 18 glyph | `trailingIconSize` + 2 |
| suggestion card | the bar's width, rows inset 4, 2 above each row, 4 at the end, row radius 4 | `rowSideInset`, `rowGap`, `cardBottomPadding` |
| suggestion row | glyph 16 on the chip's center, text on the address text's column | `SuggestionRowView` |
| Page Info card | 320 wide, padding 6, radius 8 | `bubbleWidth`, `inset / 2` |
| Page Info row | 28 (42 with subtitle), inset 6, icon column 26, glyph 16, 2 between rows | `PageInfoStyle` |
| Page Info text | title 12 emphasized, body 12, captions 10.5 (web: the 11 caption step) | `Typography` |
| Page Info switch | 28 x 16, the text color when on | `PageInfoToggle` |
| header buttons | 24 square, glyph 14 | `PageInfoIconButton` |
| Page Info windows | fixed width (site settings 460, site data 440, certificate 520), inset 18, height fits the page up to 640 | `PageInfoWebWindow` |

Comfortable density (34 pt bar and buttons, 15 pt text) is not drawn yet; the numbers live in
`TOOLBAR_METRICS`, so it is one change.

## States

- **Idle.** The bar is a tonal fill over the toolbar (fg at 7%), a lift on hover (10%).
  The site-info chip and the star always show (#50986). The tab's profile is never inside the
  bar, at rest or focused: it is the toolbar's profile button, at the toolbar's right.
- **Focused / editing.** No fill, a 2 pt neutral ring, the full URL, the chip's label hidden and
  its icon describing the input (search, or the highlighted suggestion's kind). Focus changes the
  look in the press's own frame; only hover eases.
- **Suggestions open.** The bar takes the card's opaque fill and squares its bottom corners; the
  card continues it with square top corners, so bar and rows are one shape. With the toolbar at
  the bottom of the pane the card opens upward and the corners swap.
- **Loading.** Stop replaces Reload in place (same box); the progress line glides with progress
  and fades out on finish. A line that just appeared starts in place.
- **Insecure.** Not secure chip label in the text color; certificate errors and dangerous sites in
  the danger red.
- **Popup open.** The chip keeps its pressed fill while Page Info is open (as a toolbar button
  does while its menu is open).
- **Narrow pane: collapse order** (`BrowserToolbarLayout`, `widthLeftByToolbarButtons`):
  1. trailing buttons hide into More while the omnibar would be under 100 pt with Forward shown:
     Design Mode and DevTools first (level 1), then the rest (level 2);
  2. pinned extensions move into the Extensions menu, last pinned first, while the omnibar would
     be under 200 pt;
  3. Forward hides; the omnibar takes what is left.
  Back, Reload, the omnibar, Extensions and More always stay. Only the buttons that fit are
  rendered, so the strip's cost does not grow with what is pinned.

Every change is one layout to the end state: a collapse step, Stop for Reload, the editing ring,
the card joining the bar. Nothing pops in after an animation; popups open in one frame and only
fade as they close.

## Page Info

The bubble is AppKit: `PageInfoController` builds the current page from the model
(`PageInfoPages`) into a native glass card (`PageInfoCardView`) in the shared popup host, so it
opens in the same frame as the click, with the size its rows need. A React page drew it from
#37369 until it was taken back; what that page added is kept (the site name's cut, the last cookie
counts, the back arrow in a right-to-left layout).

Pages, each one card, swapped in place:

- **Main.** The site (host and port, or the file path), then the connection row (chevron), the
  permissions this site has (switch each, the row opens that permission's page), Reset
  permission(s), the reload notice, Cookies and site data (chevron), Site settings (external
  mark), About this page (public web pages). Non-web pages show a single identity line. A site
  name wider than the header is cut in its middle, so its end (the registrable domain and port)
  always shows (`PageInfoSite.fittedName`); the whole name is its tooltip.
- **Security.** Back, title and site; the long summary; the details paragraph (plus the identity
  line and the engine's reason on a certificate error); Turn on warnings when the user proceeded
  past a warning ("For all sites in this profile" on Chromium); the certificate row.
- **Cookies.** The description, the third-party line when the engine blocks them, Manage
  on-device site data with "Cookies from this site: N · Sites with data: N"; Loading while the
  numbers come. A site this pane read before opens on its last numbers until the new ones arrive
  (`PageInfoSiteDataMemory`: memory only, 32 sites); Manage forgets them.
- **One permission.** Its switch, its choices as a radio group (Ask, Allow, Block with the
  default marked), Manage.

Commands are `PageInfoCommand`'s cases (`show`, `showCertificate`, `setPermission`,
`resetPermissions`, `siteSettings`, `manageSiteData`, `deleteSiteData`, `aboutThisPage`,
`reenableCertificateWarnings`, `reload`, `close`).

### Windows

Site settings, On-device site data and the certificate viewer are native windows
(`PageInfoWindows`: one per kind and pane, placed by `WindowPlacement`, in the shell window's theme
scope) whose content is a React page each (`cmux.site-settings`, `cmux.site-data`,
`cmux.certificate`, through `BrowserChromeWebHost`). A window opens once its page reported its
height, at a fixed width; it follows the height up to 640 pt, then the page scrolls. The certificate
viewer stacks its two tabs in one cell, so switching never resizes it.

- **Site settings.** Usage ("Cookies from this site: N · Sites with data: N") and Delete data; every
  permission the engine enforces with a menu of its choices (default marked); Reset permissions
  (off while nothing differs from its default); the engine note.
- **On-device site data.** Every site that stored data, this site first, with its details and a
  delete button; Loading, No site data; Done (Return).
- **Certificate viewer.** General (Issued To, Issued By, Validity Period, SHA-256 Fingerprints;
  dates in the page's language) and Details (hierarchy, fields, Export); the engine's verification
  failure under both. Export is the native save panel (PEM of the chosen certificate to the root).

The wire (`PageInfoWindowWire`, `windows.ts`): site settings `{site, origin, usage, permissions:
[{kind, setting, isDefault, choices}], canReset}`; site data `{entries: [{domain, cookieCount,
hasOtherData, isThirdParty}] | null}`; certificate `{chain: [{version, serialNumber,
signatureAlgorithm, issuer, subject, notBefore, notAfter, publicKeyAlgorithm,
subjectAlternativeNames, sha256Fingerprint, sha1Fingerprint, publicKeySHA256, pem}], failure?}`
with names `{commonName?, organization?, organizationalUnit?, summary}` and dates in ms. Commands
(`PageInfoWindowCommand`): `setPermission`, `resetPermissions`, `deleteSiteData` (a domain, or the
window's site), `exportCertificate {index}`, `close`. Escape closes every window.

## Import Cookies card

The card at the bottom of a browser page that offers to bring cookies over from the most used
browser on this Mac (`CmuxNextBrowser/UI/BrowserCookieImportCard.swift`). Native AppKit since
2026-12-01: it floats on the window's overlay host above every pane, and overlays on native
surfaces are drawn natively (Lawrence, 2026-12-01: "is this a webview? if so we need to make it
native swift"; `WebviewOverlayCallSiteTests` lists the web overlays left). Until then its line and answers
were a transparent WebKit page (`pages/cookie-import`) inside the native glass. Leo, 2026-11-07: "this looks kind of ugly, to be honest. Like
this isn't styled well." The native card drew two labels and buttons of two different kinds,
with Don't Show Again as loose gray text at another height.
Leo, 2026-11-08: "i dont like this. 1. looks bad. 2. not glass. 3. talks about too much
irrelevant stuff". It is a toast now, with one line, drawn on the glass the window's toasts use
(cmux-design-references `claude/live/sidebar-mobile-promo-banner`: an icon, one line, a link and
a close button; `cursor/live/import-nudge-dismiss-on-hover`: a quiet nudge with a close button,
not a banner).

- **Surface.** The native card is the surface the window's toasts draw on the same overlay host,
  made by the same code (`Glass.makeSurface(toastOf:)`): the shared hover surface
  (`HoverSurfaceLook`, the solid popup surface with its hairline by default, as the terminal's
  selection hint), else the toast glass a toast style or Debug Settings picks (`SurfaceRole.toast`,
  radius 9, opaque under Reduce Transparency), with the popups' elevation-2 shadow. The line's
  color fits that ground. Until 2026-12-02 the shared helper missed the hover surface, and the
  card drew clear glass beside the dark selection hint. The line and the answers are native views on it. Width: the pane's, at most 7/8 of
  the palette width (560 at Standard).
- **Layout (Standard density).** Padding 12 on every side. The browser's app icon is 32 and sits
  12 before the line. The line is `Typography.cardTitle` (the title's weight) and wraps to a
  second line, then ends with an ellipsis. The answers sit on their own row under the line, at
  the trailing edge, 8 apart, so the line never squeezes beside three buttons.
- **Answers.** The window toasts' own buttons (`CmuxToastButton`): Never for Chrome is quiet text in
  the secondary ink, Not now quiet text on a faint fill, and Import… filled with the accent. Each
  takes the first click (the card's window is never key) and lights under the pointer. When the
  row does not fit (a narrow pane, longer labels), the answers stack at the trailing edge. No key
  hints: the card never takes focus, so Return and Escape stay the page's.
- **Copy.** The title is the only line: "Import sign-ins from Google Chrome" for Chrome. The detail ("Stay signed in to your sites. Nothing leaves
  this Mac.") and the Keep in sync checkbox are gone. Keep in sync is
  Settings > Browser > Import (`browser.import.cookieSync`, on by default), and Import uses
  that setting.
- **States.** It shows once. It knows its height when made and fades in at that height, so
  there is no empty frame and no growth after it appears. After that it stays put (Leo, 2026-11-08: "the import
  cookies from google chrome card flickers sometimes"):
  - The keyboard leaving its tab hides it where it is, and the keyboard coming back shows it
    again.
  - The same offer shown again keeps the card.
  - None of these presents it again or makes a new card.

  Any answer fades it out and the chrome answers the host. After cookies came over by any path
  (this card, File > Import from Browser, Import Cookies from Browser) it never shows again.

## Bookmarks bar

The strip under the toolbar that shows the Bookmarks Bar folder's items. It is native AppKit
(`CmuxNextBookmarks/UI/BookmarksBarView.swift`, `BookmarkBarItemView.swift`, `BookmarkFolderMenu.swift`,
`BookmarksBarView+Drag.swift`), filled by the app through `BookmarksBarSource`
(`BookmarksBarHostSource` over the app's `BookmarksBarHost`, the same model path as the star and the manager page).

- **Hosting.** Each browser tab's chrome holds one bar view as its accessory bar (height
  `controlHeight + space2`). The bar paints no fill: the chrome gives the accessory band the toolbar's
  fill, so the toolbar and the bar read as one band. No glass (the toolbar has none). A bar off its
  window rebuilds when it is shown again.
- **Layout (Standard density, pt).** Items `controlHeight` tall, `space1` apart, from the pane chrome
  inset; a small icon and the title in the body step; widest item `tabMaxWidth * 0.8`. What does not fit
  goes behind the chevron; Other Bookmarks keeps the trailing end when it has anything.
- **States.** No fill at rest, the gray hover fill fading at the quick motion step, the pressed fill
  at once. Empty bar with Other Bookmarks: the caption hint in the faint ink. A drop shows a 2 pt
  line between items.
- **Menus.** Folders, the chevron and Other Bookmarks open a native `NSMenu` (a submenu fills when it
  opens) with Open All past one link and "(empty)" for none. Right-click is the registry's Bookmark or
  Bookmarks Bar menu.
- **Clicks.** Click opens in the tab, Cmd-click or the middle button in a background tab, Shift or
  Cmd-Shift in a new tab. Drag an item to reorder it (pasteboard type `com.cmuxterm.bookmark-id`);
  drop a link to bookmark it there.

## Bookmark edit bubble

The "Bookmark Added" / "Edit Bookmark" card the omnibar star opens
(`webviews/src/browser-chrome/bookmark-edit/BookmarkEditBubble.tsx`, page `pages/bookmark-edit`,
host `CmuxNextBookmarks/Page/BookmarkEditBubble.swift`, gallery `browser-chrome.bookmark-edit`).
It is the native SwiftUI form's look and behavior, now drawn by a page. References: chrome
`menus-extensions-popover` (a small anchored card under a toolbar control) and cmux
`browser-toolbar-icon-alignment` (the star's anchor).

- **Hosting.** The shared native popup (`NativePopupHost`) under the star, the glass card behind
  the page. Width half the palette's; height the page's report for each state it drew, so it opens
  at its size and never grows after it appeared. It takes the keys: the name field has them with
  its text selected.
- **Layout (Standard density).** Padding 20; the title in the body step at emphasis; 16 to a
  two-column grid (Name, Folder; labels in the muted ink, 16 to the fields, 12 between rows); 16
  to one row: More… a quiet link on the start, Remove and Done (the accent, with its Return
  keycap) at the end, all at the compact control height.
- **Folder.** The daemon's folder choices (`bookmarks.folders`), indented by depth. The menu shows
  through the app's popup host past the card's edge, so the card never grows or clips it. The host
  draws at most 1,000 rows a level, so the menu draws the first 500 folders in tree order (and the
  current one), with a search field on top that finds any folder by title, each found folder with
  the folders it is in (`parity-many-folders`).
- **Saving.** Every edit goes to the host, so Done, Return, Escape and a click outside all save
  what the card shows; Remove deletes every link to the page; More… opens the manager on it. A page
  title that arrives after the star renames a new bookmark only while its name is unedited.

| surface | variants | recommended |
| --- | --- | --- |
| bookmark edit bubble | parity (the native form), compact (the popups' padding), roomy (labels over fields) | **parity** |
| bookmark edit bubble, Folder menu | every folder in one menu (refused past 1,000 rows), nested submenus a level at a time, first 500 plus a search field | **first 500 plus search** |

**Parity** keeps the bubble as it was: the move to a page changes nothing a person sees. Compact
crowds the buttons against the fields; roomy is easier to scan but taller than the form it replaces.

## Keyboard

- Toolbar: every control is a button in tab order; Space or Return presses it. Shortcuts
  (Cmd-L, Cmd-R, Cmd-[, Cmd-], Cmd-.) stay with the action registry, not the strip.
- Suggestions: the omnibox owns the keys (Up, Down, Ctrl-N/P, Return, Shift-Delete); rows only
  report hover and click (with Cmd, Shift, Option). A press on a row never takes focus from the
  field. Rows are `option`s of a `listbox`; the field points at the highlighted one with
  `aria-activedescendant` (`idPrefix`).
- Page Info: Up and Down move between rows, Left (Right in RTL) goes back from a subpage, Escape
  closes, Space or Return activates a row or flips a switch.

## Variants and recommendation

| surface | variants | recommended |
| --- | --- | --- |
| omnibar | flat (today), outlined (hairline, no fill), capsule (fully round) | **flat** |
| suggestions | joined (today), floating (separate glass popup), two-line (title over URL) | **joined** |
| Site settings | parity (today), grouped (inset cards), segmented (choices on the row) | **parity** |
| On-device site data | parity (today), grouped (this site / third parties headed), compact (one line) | **parity** |
| Certificate viewer | list (Details shows every field's value), tabs (today: pick a field), sheet (no tabs) | **list** |
| Import Cookies card | toast (one row: the line, Never for Chrome and Import as text, one Not now button), buttons (one row of ghost, subtle and accent buttons), stacked (the line, then a row of buttons) | **toast** |

- **Flat** keeps the bar a field you can find at a glance on any wallpaper or theme, and its fill
  is what the joined card continues. Outlined reads lighter but loses the bar on busy pages and
  makes the open card look like a different object; capsule fights the 8 pt radius every pane and
  tab pill shares.
- **Joined** keeps the typed text and the rows on one column, with no gap for the pointer to fall
  through, and opaque, so page text never shows under the rows. Floating is what other popups do,
  but here it breaks the column and puts glass over a page the user is reading. Two-line fits long
  titles at the cost of half as many rows in view.
- **Site settings and site data stay at parity** with the native windows they replaced, so the
  move to React changes nothing a user sees. Segmented choices save a
  click but make every row three buttons wide and crowd the window's fixed width; the grouped site
  data list only helps once many third parties stored data, and compact rows cut the domain short.
- **List** for the certificate viewer: the native Details tab hid each value behind picking its
  field in a short table; listing every field with its value (selectable to copy) reads the whole
  certificate at once in the same window, and keeps General as today. The sheet loses the quick
  General summary under a long scroll.
- **Split** reads in order: what this is, then the quiet way out on the left and the two real
  answers together on the right, so the eye lands on Import last. Trailing puts three
  same-height targets side by side, which makes Never for Chrome look like a third button of
  equal weight. Inline saves a row in wide panes but squeezes the text in the narrow ones the
  browser pane often is.
