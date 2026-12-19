# cmux.json settings

Global app preferences live in `~/.config/cmux/cmux.json`.

For themes, fonts, transparency, and other appearance settings across Ghostty config and `cmux.json`, see [Customizing cmux's look](customizing-appearance.md).

## Automation socket trust boundary

`cmuxOnly` allows the cmux CLI and programs started from cmux terminals. This
uses the process ancestry of the caller, so a program launched inside a cmux
terminal is trusted even when it later starts another process or leaves the
terminal's original process group. Use `password` or `cmuxOnly` when untrusted
code may run inside a cmux terminal. `allowAll` also grants
access to other local macOS users and is unsafe on a shared Mac.

cmux-next reads the same `automation.socketControlMode` value and also accepts
the older spellings `disabled` (off) and `restricted` (cmuxOnly). It reads, in
order, `CMUX_NEXT_SOCKET_MODE`, `automation.socketControlMode` in cmux.json,
then the mode classic cmux saved; the first recognized value decides. A value
it does not recognize is skipped, and when no recognized value follows, the
socket fails closed to `cmuxOnly` (only processes started by cmux), not the
default. The app shows a one-line warning naming the ignored value and the mode
in effect, and the log names every ignored value. With nothing set, the default
stays `automation`.

| Value set | Mode |
| --- | --- |
| nothing (or blank) | `automation` (the default) |
| `off`, `disabled`, `password` | `off` |
| `cmuxOnly`, `restricted` | `cmuxOnly` |
| `automation`, `notifications`, `allowAll`, `openAccess`, `fullOpenAccess`, `full` | `automation` |
| anything else, with no recognized value after it | `cmuxOnly`, with a warning |

## Ghostty config live reload

cmux reads terminal settings from the Ghostty config: `~/.config/ghostty/config` and
`~/.config/ghostty/config.ghostty` (under `$XDG_CONFIG_HOME/ghostty/` when that is set),
`~/Library/Application Support/com.mitchellh.ghostty/config.ghostty`
(or its legacy `config`), and the cmux config under
`~/Library/Application Support/com.cmuxterm.app/`. cmux watches these files, every file
pulled in with `config-file`, and user theme files named by `theme` (an absolute path, or
`$XDG_CONFIG_HOME/ghostty/themes/<name>`, which defaults to `~/.config/ghostty/themes/<name>`,
for each side of a `light:…,dark:…` pair). Saving one of them reloads the
configuration the same way as Reload Configuration (Cmd+Shift+,), about 300 ms after
the last write. Atomic saves, Vim-style saves that move the old file aside, files
created after launch, and newly added includes are all picked up. A save that leaves
the contents unchanged, or a file cmux already reloaded itself (for example after
a theme change or theme preview in Settings), does not trigger another reload. A save
made while a reload is still applying reloads once more after it. Themes bundled with cmux or Ghostty.app
are not watched.

When Ghostty reports errors for the config (an unknown key, an invalid value, a missing
theme), cmux shows a notice in the corner of the window listing the first three, with a
button that opens the file at the offending line. The notice appears once per distinct set
of errors: reloads that keep the same errors stay quiet, fixing them hides the notice, and
reintroducing an error shows it again.

## `mobile.artifactFolderAccess`

Controls which files and folders cmux on iOS may browse after a chat references a directory or a directory path appears in a terminal.

```json
{
  "mobile": {
    "artifactFolderAccess": "subtree"
  }
}
```

- `subtree` (default): authorize the referenced directory and its full subtree.
- `oneLevel`: preserve the previous rule, authorizing only immediate children and listing only the referenced directory itself.

Authorization compares canonical paths after resolving symlinks. A symlink inside an authorized folder cannot grant access to a target outside that folder.

## `mobile.browserTunnel.allowOtherHosts`

Controls where the iOS "On iPhone" browser can reach through this Mac. The browser loads pages on the phone, and connections for this Mac's workspaces leave from this Mac.

```json
{
  "mobile": {
    "browserTunnel": {
      "allowOtherHosts": false
    }
  }
}
```

- `false` (default): only this Mac's `localhost` (`localhost`, `*.localhost`, `127.0.0.0/8`, `::1`) is reachable through the Mac. Other sites load over the phone's own network.
- `true`: LAN, VPN, and internet hosts are also reachable through this Mac, with names resolved on this Mac.

Link-local addresses, including the cloud metadata service at `169.254.169.254`, never go through this Mac either way; the phone loads those over its own network, as it does any host this Mac refuses. Only a phone signed in to the same account and admitted to this Mac can open connections, and they end when that phone disconnects. Turning off the embedded browser by configuration profile turns this off too.

## `paneBorderColor` and `activePaneBorderColor`

Customize split-workspace pane boundaries controlled by cmux.

```json
{
  "paneBorderColor": "#6B7280",
  "activePaneBorderColor": "#3B82F6"
}
```

- `paneBorderColor`: overrides the divider color between cmux panes in split workspaces.
- `activePaneBorderColor`: draws a border around the focused cmux pane in split workspaces.

Both settings accept 6-digit hex colors (`#RRGGBB`). Omit a key, or set it to `null`, to use the default. These settings apply to cmux's multi-surface pane layout. When `paneBorderColor` is unset, the divider uses Ghostty's `split-divider-color` if one is configured.

## `ui.reducedBackgrounds`

Draws windows in the plain theme color.

```json
{
  "ui": { "reducedBackgrounds": true }
}
```

- `false` (default): windows draw the background you chose (`appearance.background`, a workspace's or a pane's own picture) and the window material (`appearance.backgroundOpacity`, `appearance.backgroundBlur`).
- `true`: no painting, shuffled painting, desktop or system wallpaper, and no glass, frost or see-through window: every window is opaque in its theme's background color, as with macOS Reduce Transparency. This also overrides Ghostty's own `background-opacity` and `background-blur` while on.

It changes only what is drawn. Your `appearance.*` values and workspace and pane pictures stay as they are, and turning it off brings them back. Change it in **Settings > Appearance > Window Background** or with `cmux settings set ui.reducedBackgrounds true`.

## `appearance.fontSmoothing`

How text draws in cmux's own controls (tab titles, the sidebar, the command palette, menus, toasts, dialogs) and in its web pages (chat, Settings, New Tab). It follows the CSS `-webkit-font-smoothing` values.

```json
{
  "appearance": { "fontSmoothing": "auto" }
}
```

- `"auto"` (default): no override. Native controls use the Mac's own font smoothing (or none, if you turned it off for every app with `defaults -currentHost write -g AppleFontSmoothing -int 0`), and each web page keeps its own CSS. This is the look cmux had before the setting existed.
- `"antialiased"`: thin, grayscale strokes everywhere, the look of `-webkit-font-smoothing: antialiased`. Small or dim text gets lighter: about 15% less ink for dark text on light, about 27% less for light text on dark, more so on a 1x display.
- `"subpixel"`: the heavier macOS font smoothing everywhere, the look of `-webkit-font-smoothing: subpixel-antialiased`, even if smoothing is off for every app.

`"system"`, the earlier name, still reads as `"auto"`.

Web pages, tab titles and the sidebar change at once. Other native controls change after cmux restarts: macOS fixes an app's text weight when the app first draws text. Terminal text is not changed; it keeps Ghostty's `font-thicken`. Change it in **Settings > Appearance > Density and Motion** or with `cmux settings set appearance.fontSmoothing subpixel`.

## `app.windowTitleTemplate`

Opt-in template for the macOS `NSWindow.title`. Leave it unset or set it to an empty string to keep the default behavior, where the title follows the active workspace title or current directory.

```json
{
  "app": {
    "windowTitleTemplate": "[cmux:{windowToken}] {activeWorkspace}"
  }
}
```

Supported placeholders:

- `{windowId}`: the persisted per-window UUID.
- `{windowToken}`: the first 8 characters of the persisted window UUID.
- `{activeWorkspace}`: the active workspace title, falling back to the default title when the workspace title is blank.
- `{activeDirectory}`: the active workspace's current directory.
- `{defaultTitle}`: the title cmux would have used without a template. For `cmux ssh` and Cloud workspaces it ends with the host, as in `build · big-red`.
- `{appName}`: `cmux`.

For tiling window managers such as AeroSpace or yabai, match on the stable token in the title. For example, the template above gives each restored macOS window a title containing `[cmux:abcd1234]`, so a rule can match `\\[cmux:abcd1234\\]`. The token is stable across relaunches for restored windows because it comes from the persisted window UUID.

## `app.confirmQuit`

Controls when cmux asks before quitting:

- `always`: show the quit confirmation on Cmd+Q or app quit.
- `dirty-only`: show it only when a workspace has a terminal or panel that reports close confirmation is needed.
- `never`: quit immediately.

Default: `always` for stable, nightly, and RC builds. DEV builds always behave as `never`, regardless of the file setting, so tagged development builds can be replaced without a full-screen quit dialog.

The older boolean `app.warnBeforeQuit` still works as a fallback when `app.confirmQuit` is not set. `true` maps to `always`; `false` maps to `never`.

## `tabs.swapCmdTAndCmdN`

Which of Cmd-T and Cmd-N opens a tab and which opens a workspace.

```json
{
  "tabs": { "swapCmdTAndCmdN": true }
}
```

- `false` (default): Cmd-T opens a tab in the focused pane. Cmd-N opens a workspace.
- `true`: Cmd-T always opens a workspace in the current group and Cmd-N always opens a tab.

Both open the New Tab page. The strip's + button always opens a tab. A key you bind yourself in `shortcuts.bindings` for `newTab` or `newTab.default` wins over the swap. Change it in **Settings > General > Tabs** or with `cmux settings set tabs.swapCmdTAndCmdN true`.

## `tabs.commandDigits`

What Cmd-1 to Cmd-9 select.

```json
{
  "tabs": { "commandDigits": "tabs" }
}
```

- `"workspaces"` (default): Cmd-1…9 go to sidebar items (`sidebar.numbering` decides which count) and Ctrl-1…9 go to the focused pane's tabs.
- `"tabs"`: the two trade keys. Cmd-1…9 go to the focused pane's tabs (Cmd-9 is the last tab) and Ctrl-1…9 go to sidebar items.

A key you bind yourself in `shortcuts.bindings` for `selectWorkspaceByNumber` or `selectSurfaceByNumber` wins, and then neither moves. Change it in **Settings > Keyboard > Sidebar Navigation** or with `cmux settings set tabs.commandDigits tabs`.

## `tabs.verticalTabs` and `tabs.verticalTabsExpandOnHover`

Whether workspaces show their tabs as a vertical list beside their panes, as in Edge and Chrome, instead of the horizontal tab bar.

```json
{
  "tabs": { "verticalTabs": true, "verticalTabsExpandOnHover": false }
}
```

- `tabs.verticalTabs`: `false` (default) keeps the horizontal tab bar. `true` shows vertical tabs in every workspace. This is **Use Vertical Tabs for All Workspaces**.
- `tabs.verticalTabsExpandOnHover`: `true` (default) widens a list collapsed to icons to show the titles while the pointer is over it.

To change it without Settings, right-click the empty part of a tab bar or tab list and choose **Turn On Vertical Tabs** or **Turn Off Vertical Tabs**. The row sets `tabs.verticalTabs`, so every workspace follows.

The same menu has **New Tab**, **Reopen Closed Tab**, **Bookmark All Tabs**, **Move All Tabs to a New Workspace**, **Collapse Tabs** (icons only, for every workspace), **Auto-Expand Tabs on Hover** and **Task Manager**.

The list has pinned tabs at the top, tab groups with their color bar, the speaker to mute a tab, drag to reorder and the same tab right-click menu as the tab bar. A workspace showing vertical tabs lists no tab rows under its row in the sidebar, even with `sidebar.showWorkspaceTabs` on: its own list shows them.

Change both in **Settings > General > Tabs** or with `cmux settings set tabs.verticalTabs true`.

## Tab bar (removed: `tabs.tabBar`)

Every pane shows its horizontal tab bar: terminals, browsers, agent chats and the chat dock. The exception is a workspace showing vertical tabs (`tabs.verticalTabs`), whose panes list their tabs on their leading edge. A workspace is a vertical tab in the sidebar, and a pane's tab bar holds tabs inside it.

The only way to hide one pane's tab bar is **Hide Tab Bar** in the command palette (Cmd-Shift-P) or the pane's right-click menu. While the bar is hidden, the same entry reads **Show Tab Bar**. The CLI keeps `cmux pane toggle-tab-bar`. Cmd-T always opens a tab in the current workspace, also in a pane that hides its tab bar (the tab bar then shows); Cmd-N opens a new workspace. **New Horizontal Tab** (no default key) turns the focused pane's tab bar on and opens a tab there.

The `tabs.tabBar.terminal`, `tabs.tabBar.browser` and `tabs.tabBar.agent` settings were removed. A cmux.json that still sets them (`"auto"`, `"always"` or `"never"`) loads without an error, and the value is ignored: the tab bar shows. `cmux settings set` refuses them as removed.

## `tabs.newTabPosition`

Where Cmd-T puts a new tab.

```json
{
  "tabs": { "newTabPosition": "afterCurrent" }
}
```

- `"afterCurrent"` (default): right after the selected tab. A selected tab in a tab group puts the new tab after the group; it doesn't join the group.
- `"end"`: after the pane's last tab, as in Chrome and Edge.
- `"start"`: first, right after the pinned tabs.

The setting applies to what you open with Cmd-T. The + button has its own setting, `tabs.newTabButtonPosition` (below). A script's `cmux tab new` still adds the tab at the end.

To put one new tab in a specific place, whatever the setting, use these commands (Cmd-Shift-P, the CLI, or MCP). They have no default key; you can assign one in **Settings > Keyboard Shortcuts**.

| Command | CLI |
|---|---|
| **New Tab After Current Tab** | `cmux tab new-after-current` |
| **New Tab at Start** | `cmux tab new-at-start` |
| **New Tab at End** | `cmux tab new-at-end` |

**New Tab to the Right** in a tab's right-click menu always puts the new tab right after that tab. Change the setting in **Settings > General > Tabs** or with `cmux settings set tabs.newTabPosition end`.

## `tabs.newTabButtonPosition`

Where the + button after the last tab puts a new tab. The **New Tab** row of vertical tabs follows it too. It takes the same values as `tabs.newTabPosition`; the default is `"end"`.

```json
{
  "tabs": { "newTabButtonPosition": "end" }
}
```

- `"end"` (default): after the pane's last tab, next to the button.
- `"afterCurrent"`: right after the selected tab, like Cmd-T's default.
- `"start"`: first, right after the pinned tabs.

Option-click on the + (a tab of the selected tab's kind) goes to the same place. Change the setting in **Settings > General > Tabs**, in the command palette, or with `cmux settings set tabs.newTabButtonPosition afterCurrent`.

## `tabs.newTabTemplate`

Your work style: what Cmd-T and Cmd-N open. The first run asks it, and Settings shows it as **Settings > General > Workflow > Work style** (the palette: Work Style).

```json
{
  "tabs": { "newTabTemplate": "terminal" }
}
```

- `minimal` (the default): GUI. Cmd-T opens the New Tab page: the composer, with its folder and machine, and nothing else. Cmd-N opens a new workspace on that page. Ctrl-` opens a terminal (New Terminal Tab).
- `terminal`: Terminals. Cmd-T opens a terminal, not the New Tab page, and Cmd-N opens a new workspace with a terminal. Ctrl-` opens the New Tab page (New Tab Page), which draws `minimal`.

Ctrl-` always opens the kind the work style does not. A key you set yourself for New Terminal Tab or New Tab Page (`shortcuts` in cmux.json, or Settings > Keyboard Shortcuts) wins over this.

GUI in Settings clears the key. The first run calls the two Agents First and Terminal First. On the command line: `cmux settings set tabs.newTabTemplate terminal`.

The Cards, Default, Threads and Console pages no longer ship as templates: each is now a New Tab page you build and edit yourself with [`tabs.newTabApp`](#tabsnewtabapp). Start from its folder in `skills/cmux-customization/templates/` (`newtab-cards`, `newtab-calm`, `newtab-threads`, `newtab-console`): copy it to `~/.config/cmux/customize`, then run `cmux settings set tabs.newTabApp local/customize`. A config that still names `cards`, `default`, `threads`, `console`, `classic` (the Terminal, Browser and Agent page) or the older `composer` shows `minimal`.

## `tabs.newTabApp`

An extension that draws over the New Tab composer, by its app id. The extension implements
`cmux.newtab/1` (see `cmux-tui/crates/cmux-extension-sdk/README.md`). Unset (the default), cmux
draws its own page, as above.

```json
{
  "tabs": { "newTabApp": "local/showcase-newtab" }
}
```

- The page shows only the extension's view: its greeting, buttons and lists, in the app's look.
- If the extension is not installed, is hidden or disabled, or its view fails, cmux draws its own page.
- Go back to cmux's own page with `cmux settings reset tabs.newTabApp`.
- The change applies to the next New Tab page. The native New Tab page (`tabs.nativeNewTabPage`)
  does not use it.

Change it in **Settings > General > Tabs**, in the command palette, or with
`cmux settings set tabs.newTabApp local/showcase-newtab`.

## `app.forkConversationDefaultDestination`

Controls what the tab right-click `Fork Conversation` item does. The submenu still exposes every destination.

Values: `right`, `left`, `top`, `bottom`, `newTab`, `newWorkspace`.

Default: `right`.

## `terminal.agentHibernation`

Routine Agent Hibernation is opt-in. cmux hibernates idle background agent
processes to free RAM and CPU, then resumes each one with its saved session
when you visit its tab. Independently, memory pressure (critical system pressure,
or aggregate pressure below) can use the same lossless hibernation lifecycle even
when routine hibernation is disabled.
See [agent-hooks.md](agent-hooks.md#agent-hibernation) for the full eligibility
rules, confirmation settle window, and resume behavior.

```json
{
  "terminal": {
    "agentHibernation": {
      "enabled": true,
      "idleSeconds": 5,
      "maxLiveTerminals": 12
    }
  }
}
```

- `enabled`: turn routine Agent Hibernation on. Default: `false`. Aggregate-pressure safety hibernation remains available when this is `false`.
- `idleSeconds`: seconds a background idle agent terminal must be quiet before it can hibernate. A ~60s confirmation settle window still applies on top of this. Default: `5`. Range: `5`-`604800`.
- `maxLiveTerminals`: the target used only by opt-in routine hibernation before it hibernates the oldest idle background terminals. It is not a global memory or agent limit, and aggregate-pressure handling does not use it. Default: `12`. Range: `1`-`256`.

### Aggregate memory-pressure safety policy

cmux prefers macOS's resource-coalition physical footprint, which includes the
cmux process and its descendants. The private coalition layout is enabled only
on OS releases with a validated ABI; if the API or validation is unavailable,
cmux uses a complete, de-duplicated descendant process tree. An incomplete
listing is treated as unavailable and cannot authorize hibernation. Relative
percentages (warning at 50% and critical at 70% of installed physical memory,
with an optional 20%/10% available-memory corroboration) decide only when to
offer the idle-only pass. They are signals, not a memory ceiling or a limit on cmux.

While the same complete pressure remains through the existing
confirmation window, cmux considers every currently eligible idle, non-visible
agent through the ordinary lossless Agent Hibernation lifecycle. The scheduled
routine pass retains its oldest-activity ordering; the pressure pass considers
all eligible agents, so its encounter order does not limit or prioritize which
agents are eligible. The existing `idle` lifecycle state, terminal-input check,
transcript/process identity validation, and visible-panel protection remain
required; if those proofs are unavailable, that candidate is left running. This
policy never caps memory use, caps the number of agents/panes/processes,
throttles or blocks new work, or terminates active or visible work. Hibernated
agents resume from their saved session exactly as routine Agent Hibernation does.

Enable routine hibernation from the command palette (`⌘⇧P` -> Enable Agent Hibernation), from **Settings > Terminal > Agent Hibernation**, or with `cmux settings set terminal.agentHibernation.enabled true`.

## `navigation.history.scope`

What a Go Back / Go Forward step is (the toolbar arrows, Option-Cmd-, and Option-Cmd-., Ctrl-- and Ctrl-Shift--, the palette, `cmux history back` / `forward`).

```json
{
  "navigation": {
    "history": { "scope": "workspaces" }
  }
}
```

- `workspaces` (default): a step is a workspace or a top page (Home, the App Store). Focus changes inside a workspace are not steps; going back to a workspace returns to the tab and pane it last had focused.
- `everything`: every tab, pane and page focus is a step, as in earlier builds.

A web page's own Back and Forward (⌘[ and ⌘] in a browser tab) stay the page's history. Anywhere else ⌘[ and ⌘] do nothing: Go Back and Go Forward are ⌥⌘, and ⌥⌘. (⌥⌘[ and ⌥⌘] are Previous / Next Space). Change it in **Settings > General > History** or with `cmux settings set navigation.history.scope everything`.

## `layout.newPanePlacement` and `layout.tileBrowsers`

Where a new terminal or browser opens when you create it (New Terminal, Cmd-T, the strip's +, the palette).

```json
{
  "layout": { "newPanePlacement": "split", "tileBrowsers": false }
}
```

- `newPanePlacement: "tab"` (default): a new tab in the focused pane.
- `newPanePlacement: "split"`: a new pane, the same as New Pane (Auto Layout) (Ctrl-Cmd-N). The largest pane on screen splits along its longer side, like Zellij. A docked column never splits. The new terminal starts in the focused terminal's folder.
- `tileBrowsers` (default `false`): with `split`, new browsers also get their own pane instead of a tab.

The CLI and MCP always open a tab, so scripts get a predictable result; a command that names a pane opens in that pane. Change these in **Settings > General > Columns** or with `cmux settings set layout.newPanePlacement split`.

## `layout.focusFollowsMouse`

Off by default: hovering or scrolling over a pane leaves keyboard focus where you type, and only a click or the keyboard moves it. Turn it on to have the pointer focus panes, as a click does: a terminal, browser, Markdown viewer, agent chat or Home. The scroll still reaches the pane.

```json
{
  "layout": { "focusFollowsMouse": true }
}
```

- `false` (default): only a click or the keyboard moves focus.
- `true`: the pointer entering a pane, the first scroll of a gesture, or a mouse-wheel notch focuses the pane under the pointer.

With it on, focus still stays where it is for momentum (the coast after a flick that started in another pane), for a scroll that moves columns or rows, while a mouse button is held, within a second of typing, and over a window that is not active. A pointer that stays inside one pane does not undo a keyboard move to another pane. Change it in **Settings > General > Columns**, with **Focus Follows Mouse** in the command palette (Cmd+Shift+P), or with `cmux settings set layout.focusFollowsMouse true`. It replaces `layout.focusPaneOnScroll`, which was on by default.

## `layout.fadeInactivePanes`

Off by default. Turn it on to fade every pane except the one you are working in: when focus moves to another pane, the pane you left fades under a light veil of the pane color, and the pane you moved to fades back to full strength. With one pane on screen nothing fades.

```json
{
  "layout": { "fadeInactivePanes": true }
}
```

The fade's strength is the theme's inactive-pane dim (Debug Settings: `panes.inactiveDimming`); a Ghostty `unfocused-split-opacity` you set still wins. Change it in **Settings > General > Scrolling and Focus**, with **Fade Inactive Panes** in the command palette (Cmd+Shift+P), or with `cmux settings set layout.fadeInactivePanes true`.

## `layout.scrollAreas`

Side-by-side panes that do not fit scroll sideways instead of shrinking below **Minimum Pane Width** (`layout.minimumPaneWidth`). This works in docked columns, in columns of the strip and on a screen without columns.

```json
{
  "layout": { "scrollAreas": true }
}
```

- `false` (default): today's layout. A column widens to fit its splits, and a docked column refuses a split that has no room.
- `true`: a column keeps its width, and its splits scroll inside it. Each pane keeps the minimum width. Hold Command and swipe sideways with two fingers, or use Command and Shift with the mouse wheel, over the panes (with `layout.scrollModifier` set to `none`, no Command). Focus (Cmd-Opt-arrows, a click, the CLI with focus) scrolls the focused pane into view. Cmd-Opt-Left and Cmd-Opt-Right step through the panes, then go on to the next column.

Change it in **Settings > General > Columns** or with `cmux settings set layout.scrollAreas true`. The design is in `plans/cmux-next/scroll-areas-DESIGN.md`.

## `layout.scrollModifier`

Which scroll moves columns and rows, and which scrolls the pane under the pointer.

```json
{
  "layout": { "scrollModifier": "command" }
}
```

- `command` (default): a plain scroll, with the trackpad or the mouse wheel, in any direction, always scrolls the pane under the pointer (terminal scrollback, a web page, a wide table). Command + Scroll moves the layout from anywhere on the screen: sideways scrolls the columns, up and down scrolls the rows of the column under the pointer. In a column whose rows all fit, Command + Scroll up and down scrolls the columns. Over a scroll area, Command + Scroll sideways moves the area first. On a canvas, Command + Scroll pans the canvas. A plain scroll still moves the layout over the gaps between panes (also while a Chromium page shows) and over the columns scrollbar.
- `none`: a sideways scroll moves the columns unless the pane under the pointer scrolls sideways itself, and rows scroll over the gaps between them or with Command held.

The first event of a trackpad gesture decides what the whole gesture scrolls, including its momentum: pressing or releasing Command midway changes nothing. Each mouse-wheel notch decides on its own. Scrolling a pane does not move keyboard focus unless **Focus Follows Mouse** (`layout.focusFollowsMouse`) is on. On a columns screen, Command + Scroll is always the layout's, over a terminal, a chat or a browser alike, and also in browser focus mode (focus mode gives the page your keys, not Command + Scroll). This holds even when the columns fit: the columns follow your fingers and spring back, and the pane never scrolls or goes Back or Forward. A web page that uses Command + Scroll itself, such as Figma or Excalidraw, keeps it (`layout.pagesHandleCommandScroll`). Change it in **Settings > General > Columns** or with `cmux settings set layout.scrollModifier none`.

## `layout.pagesHandleCommandScroll`

Whether a web page that uses Command + Scroll itself keeps it, such as Figma or Excalidraw zooming their canvas.

```json
{
  "layout": { "pagesHandleCommandScroll": true }
}
```

- `true` (default): when a Command + Scroll begins over a Chromium page, cmux asks the page first. A page that cancels the Command + wheel event (`preventDefault`) gets the whole gesture, momentum included. Over any other page, Command + Scroll moves the columns. If the page does not answer within about two frames, the columns move.
- `false`: Command + Scroll over a page always moves the columns, as over a terminal.

It applies with `layout.scrollModifier` set to `command`. A page inside a frame from another site counts as not using Command + Scroll. A page that cancels every wheel event (some code editors, maps and spreadsheets) also keeps Command + Scroll; turn this setting off to pan the columns over them. Pages in the WebKit engine are not asked: Command + Scroll moves the columns over them. Change it in **Settings > General > Columns**, in the command palette (Cmd-Shift-P, "Web Pages Get Command + Scroll First"), or with `cmux settings set layout.pagesHandleCommandScroll false`.

## `workspaces.newPlacement`

Where a new workspace goes in the sidebar when you do not pick a place: Cmd-N, New Workspace in the palette or menu, the sidebar's +, `cmux workspace new`, Home, a tab moved to a new workspace, a link opened in a new workspace, and a workspace an agent opens.

```json
{
  "workspaces": { "newPlacement": "afterCurrent" }
}
```

- `"afterCurrent"` (default, as in cmux classic): right after the workspace the window shows, inside that workspace's group when it has one. If that workspace closes before the new one appears, the new one takes its place. Made from a group's + while none of that group's workspaces is shown, it goes last in that group. When the shown workspace is pinned, is Home, or is on another machine, the new one goes to the top. It never goes to the end of the sidebar.
- `"top"`: first in the group of the workspace the window shows, when that workspace is in a group. When it is not in a group, first in the workspace list, above every group. Pinned workspaces stay above it in the Pinned section, and it goes below the Home row when the list shows one.
- `"bottom"`: last in the group of the workspace the window shows. When that workspace is not in a group, after the last workspace that is not in a group.

So under every value, a new workspace opened while you are in a group stays in that group.

A place you pick always wins: a tab dropped on a gap in the sidebar, New Workspace Above, Below, at Top or at Bottom, and New Workspace Like This. A reopened workspace (Reopen Closed Workspace) comes back where it was. The position is written to the sidebar order cmux keeps for you, so it survives a relaunch and shows the same in every window. Change it in **Settings > General > Sidebar** or with `cmux settings set workspaces.newPlacement afterCurrent`.

## `sidebar.groupByComputer`

Whether the sidebar groups workspaces by computer.

```json
{
  "sidebar": { "groupByComputer": false }
}
```

- `false` (default): one list of workspaces with no computer headers. A workspace on another computer (a Cloud machine, an SSH host) shows that computer's name first on its second line. The Pinned section and your workspace groups stay.
- `true`: a section per computer, each under a header you can collapse.

Change it in **Settings > General > Sidebar** or with `cmux settings set sidebar.groupByComputer true`.

## `sidebar.groupBy`

How the sidebar groups workspaces in the Projects list.

```json
{
  "sidebar": { "groupBy": "none" }
}
```

- `"none"` (default): keeps workspaces in their existing sidebar order.
- `"folder"`: places loose workspaces under a header for each front tab's working folder, in first-seen order. Set `sidebar.folderlessUngrouped` to `true` to put workspaces without a folder at the end without a `No Folder` header.
- `"recents"`: puts the first five top-level groups under `Projects`, then places loose workspaces under `Recents` in newest-activity-first order. Use the `Show N more` row to reveal additional groups.

Grouping disables drag reordering while it is on. Change it in **Settings > General > Sidebar** or with `cmux settings set sidebar.groupBy folder`.

## `sidebar.density`

Controls how much detail each workspace row shows and how much vertical space it uses.

```json
{
  "sidebar": { "density": "compact" }
}
```

- `"compact"` (default): the shortest rows with the minimum status detail.
- `"comfortable"`: gives rows more room while keeping the standard status details.
- `"expanded"`: shows status, age, pull request and computer details under each workspace name.

Change it in **Settings > General > Sidebar** or with `cmux settings set sidebar.density comfortable`.

## `sidebar.sections.hidden`

Hides sidebar sections by their section id.

```json
{
  "sidebar": { "sections": { "hidden": ["sec_pinned"] } }
}
```

The default is an empty list (`[]`). The section containing the selected workspace stays visible so the current workspace remains reachable. Set the value with a JSON array, for example `cmux settings set sidebar.sections.hidden '["sec_pinned"]'`.

## `sidebar.sections.order`

Places sidebar sections in a chosen order within their part of the sidebar.

```json
{
  "sidebar": { "sections": { "order": ["sec_pinned", "sec_workspaces"] } }
}
```

The default is an empty list (`[]`), which keeps the normal order. List section ids in the order you want them to appear. The built-in pinned and workspace sections use `sec_pinned` and `sec_workspaces`. Set the value with a JSON array, for example `cmux settings set sidebar.sections.order '["sec_pinned", "sec_workspaces"]'`.

Read any of these values back with `cmux settings get <key>` after changing them, for example `cmux settings get sidebar.sections.order`.

## `workspaces.autoName`

Whether a workspace you have not named takes its name from its front tab (the selected tab of its most recently focused pane).

```json
{
  "workspaces": { "autoName": true }
}
```

- `true` (default): while a workspace keeps the name cmux gave it (`workspace-N`) and has no title, its sidebar row shows a name from its front tab. A browser tab gives its page's title, an agent chat gives its chat's title (a chat with no title yet gives nothing), and a terminal gives its title, or its folder's name while the title is only the shell's name (`zsh`, `bash`, `fish` and the like). A tab you renamed gives the name you gave it. The row follows the front tab as it changes.
- `false`: the row shows the workspace's own name.

A name you give the workspace always wins: once you rename it (from the sidebar, the palette, the menu or `cmux workspace rename`), it keeps your name. This is not the classic app's `automation.workspaceAutoNaming`, which asks an agent to summarize the conversation. Change it in **Settings > General > Sidebar** or with `cmux settings set workspaces.autoName false`.

## `sidebar.numbering`, `sidebar.cmd9`, `sidebar.stepping`, `sidebar.steppingWraps`

How ⌘1…⌘9 and ⌘⌃] / ⌘⌃[ walk the sidebar. Both walk one list: every visible top-section item (Home, the App Store, any item you add on top), then the workspace rows in the order the sidebar shows them. Rows inside an expanded group count one by one; a collapsed group is one stop, and going to it shows its first workspace. The Settings and account row at the bottom is not part of the walk.

```json
{
  "sidebar": {
    "numbering": "allItems",
    "cmd9": "last",
    "stepping": "allItems",
    "steppingWraps": true
  }
}
```

- `numbering`: `allItems` counts every item (Home = ⌘1, App Store = ⌘2, the first workspace = ⌘3); `workspacesOnly` numbers only the rows (the first workspace = ⌘1, as in classic cmux). Default: `allItems`.
- `cmd9`: `last` makes ⌘9 the last item, as in browsers; `ninth` makes it the ninth. Default: `last`.
- `stepping`: what ⌘⌃] and ⌘⌃[ step through, `allItems` or `workspacesOnly`. Default: `allItems`.
- `steppingWraps`: past the last item the next one is the first again. Default: `true`.

Change them in **Settings > Appearance > Sidebar** or with `cmux settings set sidebar.numbering workspacesOnly`.

## `sidebar.showAgentActivity`

Shows a loading spinner on sidebar workspace rows that currently have running coding agents or active manual loaders.

```json
{
  "sidebar": {
    "showAgentActivity": true,
    "loadingSpinnerPosition": "leading",
    "notificationBadgePosition": "leading"
  }
}
```

- `showAgentActivity`: show the spinner at all. Default: `true`. It is a live status signal, so it stays visible even when `sidebar.hideAllDetails` is on. Toggle it from **Settings > Sidebar > Show Loading Spinner**.
- `loadingSpinnerPosition`: `leading` (left, sharing the unread-badge slot) or `trailing` (right, in the close-button corner). Default: `leading`.
- `notificationBadgePosition`: which side the unread notification badge sits on, `leading` or `trailing`. Default: `leading`.

The spinner is compositor-driven (a Core Animation transform run by the render server), so it costs no per-frame CPU and pauses automatically while the window is occluded or Reduce Motion is on. Toggle it manually per workspace with `cmux workspace loading <on|off> [--id <name>]`; each `--id` is a separate loader and the command prints the workspace state as `before=ON;after=OFF`.

## `sidebar.compactAgentStatus`

Puts the workspace's own status on one line, like the Claude desktop session list: one small colored glyph, then the title. Agent hooks report each coding agent's state as a status entry (for example Claude Code's "Running" or "Needs input"), and by default every one gets its own row under the workspace title, next to the branch and directory line and the pull request rows. With `compactAgentStatus` on, those rows fold into the glyph, along with the notification preview, the unread count badge and the loading spinner, and a long title stops wrapping. Hover the glyph for the agent, pull request, branch, and directory details, plus the config profile an agent launched under when it isn't the default (`CLAUDE_CONFIG_DIR=~/.claude-outlook` shows as `outlook`).

Lines you added yourself stay where they are: the workspace description, your own status keys, logs, progress, ports, the checklist, and a remote workspace's connection row with its Reconnect button. The Rust `cmux` has no `set-status` verb yet, so scripts cannot add such a line from the CLI.

```json
{
  "sidebar": {
    "compactAgentStatus": true
  }
}
```

The glyph shows the loudest state that applies:

| State | Glyph |
| --- | --- |
| An agent reported an error | red warning triangle |
| An agent needs input | amber dot |
| An agent is running through subagents | pulsing gray connected-points glyph |
| An agent is waiting on a background command, a scheduled wakeup or a CI run | gray hourglass |
| An agent is running | pulsing gray dot, in place of the loading spinner |
| An agent is starting (no state reported yet) | dashed ring |
| Unread notifications | blue dot, in place of the unread count badge |
| Open pull request | gray pull request glyph |
| Merged pull request | purple merge glyph |
| Closed pull request | gray pull request glyph with a minus badge |
| Agent idle (done, seen) | gray checkmark |
| Branch, no pull request | gray branch glyph |
| Plain terminal | none; the title starts at the row's edge |

The hourglass only goes up when every running agent in the workspace reported that it is waiting, so a second agent still working keeps the row running.

cmux does not fetch a pull request's checks or mergeability, so an open pull request is gray whatever CI says. A pull request whose state repeated refresh failures could not confirm does not set the glyph at all.

Change any of them with `sidebar.compactStatusIcons`, a map from state to an [SF Symbol](https://developer.apple.com/sf-symbols/) name. The states are `error`, `needsInput`, `subagents`, `running`, `waiting`, `starting`, `unseen`, `pullRequestOpen`, `pullRequestMerged`, `pullRequestClosed`, `idle`, `branch` and `terminal`. Colors stay the same; a configured symbol replaces the badge too, draws at full size, and a name that does not render falls back to the built-in symbol. The built-in pull request and merge glyphs are drawn by cmux, since the SF Symbols ones are too narrow at sidebar size; name them `cmux.pullrequest` and `cmux.merge` to use them for another state.

```json
{
  "sidebar": {
    "compactAgentStatus": true,
    "compactStatusIcons": {
      "terminal": "apple.terminal",
      "needsInput": "hand.raised.fill",
      "idle": "moon.zzz"
    }
  }
}
```

- Default: `false`.
- Only agent-owned status keys lose their rows (`claude_code`, `codex`, and the other built-in agent integrations). Status under any other key keeps its row.
- The notification preview moves to the top of the tooltip too. Rows you added yourself (a workspace description, status under other keys, logs, progress, ports) keep their lines.
- Workspace group headers show a glyph, after the group name, for the workspaces without a row of their own: the anchor workspace while the group is expanded, and every member once it is collapsed. Only states that ask for attention appear there (error, needs input, running, unread), the loudest first; hover it to see which workspace each comes from. It replaces the header's unread count.
- The pulse is a Core Animation opacity loop capped at 30 Hz. It stops while the window is hidden or occluded, and Reduce Motion keeps the dot still.
- A pull request glyph shows whether the pull request is open, merged or closed, and nothing about its checks. cmux does not fetch CI status or mergeability for a pull request, so there is no passing, failing or conflict glyph: adding one would advertise a color no user could see. An open pull request shows gray, merged shows purple, and closed shows gray with a minus badge. See [#12807](https://github.com/manaflow-ai/cmux/issues/12807).
- Pull request and branch details follow `sidebar.showPullRequests` and the git branch toggle: turn either off and the glyph ignores it. Toggle compact status from **Settings > Sidebar > Compact Agent Status**.

## `terminal.showTextBoxOnNewTerminals` and `terminal.focusTextBoxOnNewTerminals`

`terminal.showTextBoxOnNewTerminals` opens the TextBox on newly-created terminal sessions without moving keyboard focus into it.

`terminal.focusTextBoxOnNewTerminals` opens the TextBox and focuses it for foreground terminal sessions created from the app UI, such as new terminal workspaces, tabs, and splits. Terminals created through the cmux CLI/control socket do not auto-focus the TextBox, even when this setting is enabled, so background automation does not steal keyboard focus.

## Workspace terminal font size shortcuts

Cmd+Ctrl+= and Cmd+Ctrl+- increase or decrease every terminal in the selected workspace by one point. Cmd+Ctrl+0 resets them to the current Ghostty font size. Hidden, hibernated, and Dock terminals change with visible terminals, and newly created terminals inherit the workspace size. Rebind them with `shortcuts.bindings.increaseWorkspaceTerminalFontSize`, `shortcuts.bindings.decreaseWorkspaceTerminalFontSize`, and `shortcuts.bindings.resetWorkspaceTerminalFontSize`.

## New tab, workspace and window shortcuts

| Shortcut | Action | `shortcuts.bindings` key |
| --- | --- | --- |
| Cmd+T | New Tab | `newTab.default` |
| Cmd+N | New Workspace | `newTab` |
| Cmd+Shift+N | New Window | `newWindow` |
| Cmd+Option+Shift+N | New Incognito Window | `newIncognitoWindow` |

The menu bar, the command palette, the CLI (`cmux tab new`, `cmux workspace new`, `cmux app new-window`, `cmux app new-incognito-window`) and MCP run the same actions. Cmd+Shift+N and Cmd+Option+Shift+N also work while a web page has the keyboard. Rebind or unbind each one from Settings > Keyboard Shortcuts or in `cmux.json`; a saved file applies at once:

```json
{ "shortcuts": { "bindings": { "newWindow": "cmd+shift+m", "newIncognitoWindow": null } } }
```

## New Cloud Workspace shortcut and the plus-button menu

Cmd+Shift+Y creates a workspace on the machine that owns the most recently selected Cloud workspace. If no valid Cloud workspace is remembered, it uses the first machine in the current right-hand Cloud sidebar order, including pins and manual reordering. Cmd+Y opens the New Machine flow to provision a machine deliberately. Rebind or unbind these shortcuts from Settings > Keyboard Shortcuts or with `shortcuts.bindings.newCloudWorkspace` and `shortcuts.bindings.newCloudMachine`. Both are inert unless Cloud Machines is enabled and the account is signed in.

When `ui.newWorkspace.contextMenu` is not set, the plus-button menu lists `cmux.newWorkspace` (Cmd+N), `cmux.newCloudWorkspace` (Cmd+Shift+Y), `cmux.newCloudMachine` (Cmd+Y), `cmux.newTerminal` (Ctrl+Backtick), and `cmux.newBrowser` (Cmd+Shift+L). Each row shows its current shortcut, so a rebind in Settings or `cmux.json` appears the next time the menu opens; unbound and chord shortcuts show no hint. Cloud rows appear only when Cloud Machines is enabled. A configured menu keeps your order and still shows hints for built-in rows and for actions with a `shortcut`.

## Search Tabs shortcut

Cmd+Shift+A opens Search Tabs: every tab in every window, workspace, pane and connected machine, with recently closed tabs below. Type to match a tab's title, URL, folder or the agent running in it. Return focuses and reveals the tab (or reopens a closed one), and Cmd+W closes the selected tab, or removes a closed one from the list, without closing the search. Rebind or unbind it from Settings > Keyboard Shortcuts or with `shortcuts.bindings["tab.search"]`, for example `"tab.search": "cmd+shift+f"` or `"tab.search": null`. A focused Simulator keeps Cmd+Shift+A for its own Toggle Appearance. Focus TextBox moved to Cmd+Option+A so a terminal does not take the chord.

## Tab and Space number shortcuts (Ctrl+1…9)

Ctrl+1 through Ctrl+8 select tab 1 through 8 of the focused pane and Ctrl+9 selects its last tab (`selectSurfaceByNumber`). Ctrl+Option+1…9 select Space 1…9 (`space.selectByNumber`), and Cmd+1…9 select workspaces. The keys work in every surface, including a focused terminal, so a terminal program does not receive Ctrl+1…9 while they are bound.

The first-run Number Keys screen (also under Help > Continue Setup) offers the other order: Spaces on Ctrl+1…9 and tabs on Ctrl+Option+1…9. It writes the two bindings into `cmux.json`, and choosing Tabs removes them again:

```json
{ "shortcuts": { "bindings": { "space.selectByNumber": "ctrl+1", "selectSurfaceByNumber": "ctrl+opt+1" } } }
```

A binding you set yourself for either action stays when you pick a choice. Rebind or unbind each family from Settings > Keyboard Shortcuts or `shortcuts.bindings`; the first key names the whole 1…9 family. To give Ctrl+digits back to terminal programs (for example Ctrl+6 for Vim's alternate file), set `"selectSurfaceByNumber": "cmd+opt+1"` or `null`. macOS Mission Control "Switch to Desktop N" uses Ctrl+1…9 when you turn it on in System Settings > Keyboard > Keyboard Shortcuts; macOS then takes those keys before cmux sees them.

## Space shortcuts

| Keys | Action | Id |
| --- | --- | --- |
| Ctrl+Option+Cmd+H / L | Previous / Next Space | `space.previous` / `space.next` |
| Ctrl+Option+Cmd+Left / Right | Previous / Next Space (also; not in the code editor) | `space.previous` / `space.next` |
| Option+Cmd+[ / ] | Previous / Next Space (also; not in the code editor) | `space.previous` / `space.next` |
| Ctrl+Option+Cmd+1…9 | Select Space 1…9 (9 is the last) | `space.selectByNumber` |
| Ctrl+Option+1…9 | Select Space 1…9 (the Number Keys default) | `space.selectByNumber` |
| Ctrl+Option+Cmd+N | New Space | `space.new` |
| Shift+Cmd+N | New Window, on a new space | `newWindow` |

Ctrl+Cmd+Left / Right resize the focused pane (Ghostty's `resize_split`) and Ctrl+Cmd+1…9 focus pane 1…9, so the space keys add Option. macOS keeps Ctrl+arrows and Ctrl+digits for Mission Control. Rebinding an action (Settings > Keyboard Shortcuts or `shortcuts.bindings["space.next"]`) replaces all its default keys; `null` removes them. Every space action is also in the command palette (Shift+Cmd+P), the `cmux space …` CLI and MCP: for example `cmux space next`, `cmux space select-1-9 --index 2` and `cmux space open-in-new-window --space <space>`.

## Several shortcuts for one action

A binding in `shortcuts.bindings` is one key (`"cmd+]"`) or a two-key chord (`["ctrl+b", "n"]`). To give an action more than one, list them under `any`; each item is a key or a chord, and every one runs the action:

```json
{
  "shortcuts": {
    "bindings": {
      "nextSurface": { "any": ["ctrl+tab", "cmd+]"] },
      "prevSurface": { "any": ["ctrl+shift+tab", "cmd+["] }
    }
  }
}
```

The first item is the one menus and the command palette show. Settings > Keyboard Shortcuts lists each key as its own row: changing or removing a row changes only that key in the list. An empty list (`{ "any": [] }`) unbinds the action. Keys listed this way replace the action's default keys, as a single binding does. A numbered family such as `selectSurfaceByNumber` takes one key.

## Start Agent and `app.startAgentGlobalHotKey`

Start Agent… (File menu, command palette, `cmux agent quick`, Ctrl+Cmd+Return) opens a small floating panel for one new agent session. The folder row at its top picks the folder or checkout, and the composer's chips pick the harness, model and mode. Return sends the prompt and starts the session in the background: the panel closes and the session appears in the sidebar as a new workspace, without taking focus. Cmd+Return starts it and opens it in the main window. Escape hides the panel and keeps the draft. Rebind the panel's key from Settings > Keyboard Shortcuts or with `shortcuts.bindings["palette.quickAgentChat"]`.

The panel can also open while another app is in front. This system-wide key is off by default, because it takes the key from every other app:

```json
{
  "app": {
    "startAgentGlobalHotKey": true
  }
}
```

Turn it on in Settings > General > Start Agent from Any App. Its key is a separate row, Start Agent from Any App (default Ctrl+Option+Cmd+Space), rebound from Settings > Keyboard Shortcuts or with `shortcuts.bindings["palette.startAgentFromAnyApp"]`. When another app (or another cmux global key) already holds the key, the Keyboard Shortcuts row shows a warning and the key works only inside cmux.

## Capture Screenshot to Chat and `app.captureScreenshotGlobalHotKey`

Capture Screenshot to Chat (command palette, Ctrl+Option+Cmd+S) runs the system's region picker. The screenshot goes into the focused agent chat's composer as an unsent draft, or into a new agent chat when none is focused. cmux then comes forward with the composer focused. Escape in the picker takes nothing. The picker is macOS's own, so the first capture may ask for the Screen Recording permission.

To use the same key while another app is in front, turn on Settings > General > Capture Screenshot to Chat from Any App. It is off by default, because it takes the key from every other app:

```json
{
  "app": {
    "captureScreenshotGlobalHotKey": true
  }
}
```

Rebind it from Settings > Keyboard Shortcuts or with `shortcuts.bindings["palette.captureScreenshotToChat"]`. Scripts can start the same picker with `cmux app call chat.capture.toChat '{}'`, which answers `{"session", "path", "bytes"}` once a person picks a region; `cmux app call chat.composer.get '{}'` reads back what the composer holds. A script cannot name the region itself: the call refuses one, because a picture of the screen needs a person's pick.

## Background mode and `app.hideDockIconWithoutWindows`

When you close the last cmux window, cmux keeps running, and so do your terminals and agents. By default its Dock icon stays, so a click on it opens a window again. To have cmux leave the Dock and the app switcher (Cmd-Tab) while no window is open, turn it on:

```json
{
  "app": {
    "hideDockIconWithoutWindows": true
  }
}
```

Or turn on Settings > General > Hide Dock Icon When No Windows Are Open. The cmux menu bar item (`app.showMenuBarIcon`, below) then stays as the way back; with that item off, a smaller menu bar item shows instead, with Show cmux, New Window, Settings and Quit. Opening any window brings the Dock icon back: the menu bar item, opening cmux again from Finder or Spotlight, a notification, a link, or the `cmux` CLI.

## The menu bar item and `app.showMenuBarIcon`

cmux puts a monochrome cmux icon in the macOS menu bar. Its menu, top to bottom:

- Your cmux account: your name, email and team (the team row opens the team picker), or Sign In to cmux… when you are signed out.
- Agents working: N, and Needs input: N (it jumps to the newest unread), when agents run or wait.
- Open cmux (shows the Show/Hide All Windows key when `app.globalHotKey` is on), New Workspace, Go to Home, Start Agent…
- Send Feedback, cmux Documentation, Troubleshooting and Support.
- Join the cmux Discord, Follow @cmux on X, cmux on GitHub, What's New in cmux.
- About cmux, Check for Updates… (Restart to Update instead when an update is downloaded; cmux restarts only when you choose it), Settings….
- Reveal Logs in Finder (this build's error journal folder) and Copy Logs (the build, macOS version and the problems of the last 3 days, redacted, as text to paste into a bug report).
- Sign Out (when signed in) and Quit cmux.

The Help menu and the command palette have the same Troubleshooting, Discord, X, GitHub and log commands. To remove the icon:

```json
{
  "app": {
    "showMenuBarIcon": false
  }
}
```

Or turn off Settings > General > Show Menu Bar Icon. With the icon off and no cmux window open, background mode still shows its own menu bar item, so there is always a way back to cmux. A build started by an agent (`CMUX_NEXT_NO_ACTIVATE=1`) shows no menu bar item.

## The Chief's + menu and `home.clipboardHistory`

The + button beside the Chief's message box opens a menu. Attach Files or Images… opens the file picker (files only; to send a folder, attach its files or a ZIP of it). Below it, the Clipboard section lists text and images from your clipboard, newest first: what was on it each time you opened the menu, plus, when cmux may read the clipboard without asking (below), what you copied in other apps before switching back to cmux. Click a text row to type it at the caret, or an image row to attach the image as if you had pasted it.

The history is on by default. It stays in memory on this Mac: it's never written to disk or sent anywhere, and it's gone when cmux quits. cmux reads the clipboard for it only when you open the + menu and, if macOS's clipboard privacy lets cmux read without asking (Always Allow, or a macOS before 15.4), when cmux becomes the active app. It never reads on a timer, so something you copy and replace while you're in another app doesn't show. When the history has nothing to list, the + button opens the file picker directly. It skips anything a password manager or clipboard-aware app marks as concealed, transient or auto-generated (the [nspasteboard.org](http://nspasteboard.org) types), and it skips copied files and text over 256 KB. Images of any size are kept; the oldest entries go first when the history passes its total size, but the newest one always stays. Turn it off in Settings > Privacy and Security > Clipboard History in the + Menu, or:

```json
{ "home": { "clipboardHistory": false } }
```

When it's off, cmux doesn't read your clipboard for the menu, and the Clipboard section is gone. The Chief's composer has no @-mentions, slash commands or plan mode yet, so its + menu doesn't show those rows from the agent chat's + menu.

## The Chief's + menu and `home.clipboardHistory`

The + button beside the Chief's message box opens a menu. Attach Files or Images… opens the file picker (files only; to send a folder, attach its files or a ZIP of it). Below it, the Clipboard section lists text and images from your clipboard, newest first: what was on it each time you opened the menu, plus, when cmux may read the clipboard without asking (below), what you copied in other apps before switching back to cmux. Click a text row to type it at the caret, or an image row to attach the image as if you had pasted it.

The history is on by default. It stays in memory on this Mac: it's never written to disk or sent anywhere, and it's gone when cmux quits. cmux reads the clipboard for it only when you open the + menu and, if macOS's clipboard privacy lets cmux read without asking (Always Allow, or a macOS before 15.4), when cmux becomes the active app. It never reads on a timer, so something you copy and replace while you're in another app doesn't show. When the history has nothing to list, the + button opens the file picker directly. It skips anything a password manager or clipboard-aware app marks as concealed, transient or auto-generated (the [nspasteboard.org](http://nspasteboard.org) types), and it skips copied files, text over 256 KB and images over 10 MB. Turn it off in Settings > Privacy and Security > Clipboard History in the + Menu, or:

```json
{ "home": { "clipboardHistory": false } }
```

When it's off, cmux doesn't read your clipboard for the menu, and the Clipboard section is gone. The Chief's composer has no @-mentions, slash commands or plan mode yet, so its + menu doesn't show those rows from the agent chat's + menu.

## `palette.scopes.<scope>.prefix`

The character that enters a built-in command palette scope when you type it into an empty query. Scopes: `tabs` (default `@`), `workspaces` (`#`), `commands` (`>`), `settings` (`,`) and `scopes` (`?`, the list of every scope). The value is one of `@ # > , ? ! / ; : % & + = ~ $ ^ * .`, or `"none"` to turn the prefix off. A prefix you assign moves from the built-in scope that has it by default. A keyword plus Tab (for example `tabs` Tab) enters a scope whatever its prefix.

```json
{ "palette": { "scopes": { "workspaces": { "prefix": "@" }, "tabs": { "prefix": "%" } } } }
```

## `terminal.textBoxSubmitActions`

Controls what the TextBox submit button does for new terminal sessions. Active agent sessions such as Claude, Codex, OpenCode, and Pi always use plain Text Entry so prompts go into the running agent instead of launching another command.

Press Shift-Tab in the TextBox to cycle the default action. This shortcut is `shortcuts.bindings.cycleTextBoxSubmitAction`; rebind or disable it from Settings > Keyboard Shortcuts or `cmux.json`. Right-click the submit button to pick any configured action or open this documentation.

```json
{
  "terminal": {
    "textBoxDefaultSubmitAction": "codex",
    "textBoxSubmitActions": [
      {
        "id": "codex",
        "title": "Codex --yolo",
        "kind": "commandTemplate",
        "commandTemplate": "codex --yolo -- {{prompt}}",
        "systemImage": "sparkles",
        "assetName": "AgentIcons/Codex",
        "backgroundColorHex": "#8FDBFF"
      },
      {
        "id": "custom-router",
        "title": "Custom Router",
        "kind": "commandTemplate",
        "commandTemplate": "agent-router --plan {{prompt}}",
        "systemImage": "wand.and.stars",
        "imagePath": "~/Pictures/router.png",
        "backgroundColorHex": "#3DDC97"
      }
    ]
  }
}
```

Built-in action IDs: `claude`, `codex`, `opencode`, `pi`.

Set `textBoxDefaultSubmitAction` to `text-entry` to force plain Text Entry for new terminals.
Built-in provider actions shell-quote `{{prompt}}` before pasting the command. Claude may still show its workspace trust prompt before processing the prompt. Built-ins run `claude --dangerously-skip-permissions -- {{prompt}}`, `codex --yolo -- {{prompt}}`, `opencode --prompt {{prompt}}`, and `pi -- {{prompt}}`.

Action fields:

- `id`: stable action ID.
- `title`: menu label for custom actions.
- `kind`: `textEntry` or `commandTemplate`.
- `commandTemplate`: shell command for `commandTemplate`. Include `{{prompt}}` where the prompt should be shell-quoted into the command line.
- `preservePromptAfterLaunch`: optional boolean for custom launch-only actions. When `true`, cmux submits `commandTemplate` as a provider launch command while keeping the TextBox prompt intact for the active agent session.
- `systemImage`: fallback SF Symbol name shown on the submit button.
- `assetName`: optional app asset catalog image name, for example `AgentIcons/Codex`.
- `imagePath`: optional PNG or image path for the submit button.
- `backgroundColorHex`: action color metadata as RGB or RGBA hex. The submit button fill stays white and only changes opacity between enabled and disabled states.

## `terminal.uploadCommands`

Replace the built-in `scp` for terminal file drops and pastes over SSH with a
command you choose. When you drop or paste a file into a terminal running an SSH
session, cmux normally `scp`s it to `/tmp/cmux-drop-<uuid>` on the host and types
the remote path. `terminal.uploadCommands` is an ordered list of host-scoped
rules; when the ssh destination matches a rule, cmux runs that rule's command
instead and inserts what the command prints.

```json
{
  "terminal": {
    "uploadCommands": [
      {
        "hostPattern": "*.example.com",
        "command": "my-upload \"$CMUX_UPLOAD_LOCAL_PATH\" \"$CMUX_UPLOAD_DESTINATION:$CMUX_UPLOAD_REMOTE_PATH\""
      }
    ]
  }
}
```

- `hostPattern`: an fnmatch glob matched against the ssh destination (`user@` and
  IPv6 brackets stripped, then lowercased) — the same glob style as a single
  `ssh_config` `Host` pattern (`*`, `?`; no pattern lists or `!` negation). Omit
  it, or set it to `null`, for a catch-all. When the session carries a `HostName`
  ssh option (for example a connection through a ProxyCommand broker dialled as
  `localhost`), a rule also matches that resolved host, so a pattern written
  against either the alias or the real host works.
- `command`: run through `/bin/sh -c`, **once per file**. It receives the file and
  endpoint on its environment: `CMUX_UPLOAD_LOCAL_PATH`, `CMUX_UPLOAD_REMOTE_PATH`
  (the `/tmp/cmux-drop-<uuid>` path cmux picked), `CMUX_UPLOAD_DESTINATION`,
  `CMUX_UPLOAD_PORT`, `CMUX_UPLOAD_IDENTITY_FILE`, and `CMUX_UPLOAD_SSH_OPTIONS`
  (newline-separated; the last three are unset when the session has none). The
  rest of the environment is inherited, so a one-liner resolves tools on `PATH`.
- `enabled`: set to `false` to keep a rule in the list but skip it. Defaults to
  `true`.

**First matching enabled rule wins.** If no rule matches, the built-in `scp` runs
unchanged, so other hosts are untouched.

### How the command's output is used

cmux inserts the command's **stdout** at the cursor:

- Non-empty stdout is inserted **verbatim** (with control characters stripped),
  so a rule can emit a remote path, a URL, or any reference — for example a line
  an agent in the terminal will read.
- If the command prints **nothing**, cmux inserts the shell-escaped remote path it
  chose, so the simplest rule just moves the file and behaves like the built-in.
- For a multi-file drop, each file's output is joined with spaces.

The output is **inserted, not executed** — nothing auto-submits, and you review it
before pressing Enter. Because it is inserted verbatim (rather than shell-escaped
like the built-in path), a rule's stdout should be trusted: it can land at a shell
prompt. A non-zero exit, a timeout, or cancelling from the transfer indicator
inserts nothing — exactly like an `scp` failure.

## `automation.workspaceAutoNaming`

Opt-in AI auto-naming of workspaces and tabs from agent conversation content. When enabled, cmux summarizes supported agent sessions into short sidebar and tab names using each agent's own binary, and refreshes them as the conversation topic shifts. See [workspace-auto-naming.md](workspace-auto-naming.md) for the supported adapter list and full behavior.

```json
{
  "automation": {
    "workspaceAutoNaming": true
  }
}
```

Default: `false`. Manual renames (sidebar, command palette, CLI, or `/rename`) always win: a workspace or tab you renamed yourself is never auto-named again until you clear its custom name. Enable it from **Settings > Automation > Workspace Auto-Naming**.

## `automation.agentAutoResume`

Sends `continue` to a cmux-launched agent whose turn ended on a retryable upstream error, such as the model being at capacity, an overloaded API, or a lost connection. Retries back off between attempts. When the error says when capacity returns, as the account gateway's `retry after <N>s` does once every pooled account is exhausted, the resume waits at least until then plus 30 seconds to 3 minutes, so machines sharing one pool do not all resume at once. The sidebar's **Auto-resumed ×N** marker clears once the agent finishes a turn on its own. A turn that ended waiting on a human (a question, a permission prompt, or a normal finish) is never resumed.

```json
{
  "automation": {
    "agentAutoResume": false
  }
}
```

Default: `true`. Toggle it from **Settings > Automation > Auto-Resume Agents After Errors** or the command palette.

## `agentMessages.enabled`

The app-wide switch for `cmux agent message`. When `false`, sends fail with "Agent messages are turned off (agentMessages.enabled is false).", nothing is stored, and messages already queued are marked `failed` instead of being delivered. Turning it back on does not resend them.

```json
{
  "agentMessages": {
    "enabled": false
  }
}
```

Default: `true`. Toggle it from **Settings > Automation > Agent Messages**. To turn messages off for one agent or workspace instead, see [Turning messages off](agent-messages.md#turning-messages-off).

## `diffViewer.defaultLayout`

Controls the initial layout for newly opened diff viewers.

Values: `unified`, `split`.

Default: `unified`.

```json
{
  "diffViewer": {
    "defaultLayout": "unified"
  }
}
```

The toolbar layout toggle persists the last user choice for future generated diff viewers. Passing `cmux diff --layout split` or `cmux diff --layout unified` overrides both the saved toolbar choice and this default for that invocation.

## `sidebar.beta.workspaceTodos.checklistStyle`

Workspace todos are always available. Status is inferred from live signals (agent needs input / agent running / open PR / merged PRs / dirty tree) and can be pinned manually from the glyph's status popover, the row's context menu (Status submenu, Mark as Done), the command palette, or `cmux workspace status set <lane|auto>`; checklists are managed from the row, the workspace todo pane (`cmux todo open`), `cmux todo ...`, or by agents over the control socket.

`checklistStyle` picks how a row's checklist opens from its summary line: `popover` (default) anchors a checklist popover to the summary line; `inline` expands the items under the row like round one.

```json
{
  "sidebar": {
    "beta": {
      "workspaceTodos": {
        "checklistStyle": "popover"
      }
    }
  }
}
```

Default: `enabled: false`. The setting turns on automatically the first time a status or checklist mutation succeeds from any entrypoint.

Three keyboard shortcuts drive the todo state, all editable in **Settings > Keyboard Shortcuts** or `shortcuts.bindings`:

- `markWorkspaceDone` (default `cmd+;`) pins the selected workspace's status to done.
- `cycleWorkspaceStatus` (default `cmd+shift+;`) advances the status one lane forward (todo → working → needs-attention → review → done → todo).
- `toggleChecklistItemComplete` (default `cmd+return`) toggles the highlighted checklist item in the focused todo pane or checklist popover. The default steps aside in a terminal, the code editor, an agent chat (where Cmd-Return steers the running turn) and a web page.

cmux also posts a notification when a workspace's status first reaches done, and when its checklist first becomes fully complete, so you can watch agent progress without keeping the pane open.

## `mcp.enabled` and agent sessions

Agent sessions that cmux starts through acpmux get the cmux Computer Use MCP server
(`cmux-computer-use`, [docs/computer-use/README.md](computer-use/README.md)) and, for Claude
Code, the skills `cmux:cmux-browser` and `cmux:cmux-cua`. With
`"mcp": {"enabled": true}` they also get the `cmux` MCP server with the browser REPL tools.
To turn all of these off, set the environment variable `ACPMUX_AGENT_TOOLS=0` for the acpmux
daemon (or in one acpmux profile's `env`). A Claude profile that passes
`--strict-mcp-config` opts out too and keeps only the MCP servers it names.

## `agents.launchers`

cmux resolves resume commands for the wrapper launchers it owns (Claude Teams and Codex Teams, started with `cmux agent launch-claude-teams` and `cmux agent launch-codex-teams`). A launcher cmux does not own is invisible to that resolution: a multi-account router such as [`teamclaude`](https://www.npmjs.com/package/@karpeleslab/teamclaude), an LLM-gateway front end, or any `<wrapper> run -- <agent argv>` shim execs the real agent as a child, so the capture records the inner `claude` and restore replays a bare `claude --resume <id>`. The wrapper is dropped, and whatever it provided (account fallback, quota spreading, request logging) is gone from the restored pane.

Declare the wrapper here and cmux re-supplies it whenever that session resumes.

```json
{
  "agents": {
    "launchers": [
      {
        "id": "teamclaude",
        "kinds": ["claude"],
        "detect": { "argvExecutables": ["teamclaude"] },
        "resumeArgvPrefix": ["teamclaude", "run", "--auto-fallback", "--"]
      }
    ]
  }
}
```

- `id`: stable identifier recorded on the launch capture. Letters, numbers, dots, underscores, and hyphens.
- `kinds` (or `kind` for a single value, never both): built-in agent kinds the launcher wraps, e.g. `["claude"]`. Omit the key to match every kind — an empty array is treated as a mistake, not as "every kind".
- `detect.argvExecutables`: executable names or paths that identify the launcher. A match requires the **executable** of an ancestor process — or its last path component — to equal an entry exactly, so `claude --add-dir ~/src/teamclaude-notes` never matches. Env prefixes, package runners, and interpreters are followed, up to two levels, so all of these are identified as `teamclaude`: `teamclaude run`, `node /usr/local/bin/teamclaude run`, `env VAR=1 VAR2=2 teamclaude run`, `npx --yes teamclaude run`. Only options whose shape cmux knows are skipped, and anything else ends the search rather than being guessed at — a runner option that takes a value (`npx --package <pkg> wrapper`) would otherwise make the value look like the launcher. An interpreter's own options decide what its program even is (`-e`/`-c` supply it inline, `-m` names a module, `-` reads it from stdin), so the search stops at the first option after an interpreter. In short: a wrapper is recognized in its plain forms (`wrapper run`, `node /path/to/wrapper run`, `env VAR=1 wrapper run`, `npx --yes wrapper run`), and a more exotic invocation simply resumes unwrapped. Detection walks the agent's ancestors at capture time, nearest first, and stops after 8 levels.
- `resumeArgvPrefix`: argv words placed in front of the agent's own resume argv. cmux keeps every option it would have passed to the agent directly, so the wrapper never has to restate them.
- `includesAgentExecutable`: keep the agent's `argv[0]` after the prefix. Default `false`, which suits wrappers that re-exec their own agent binary after a `--` separator; set it to `true` for `env`-style wrappers that take a full command.

Behavior notes:

- A project-level `cmux.json` (or `.cmux/cmux.json`) overrides a user-level declaration with the same `id`. The project file is resolved from the agent session's directory, not from wherever a CLI process happened to start.
- Only resume is wrapped. Fresh launches already run under the wrapper because you started them there, and a direct-mode checkpoint restore is left untouched.
- Declarations fail closed. A missing detection entry, an empty `resumeArgvPrefix`, a blank `kinds` array, or a value of the wrong type makes that one declaration unusable — the session then resumes exactly as it did before, without the wrapper. The rest of the file still applies.
- Removing a declaration is safe, and has the same effect: the capture keeps the recorded id, but nothing is re-supplied.
- Hooks keep working for the wrapped agent. When the prefix replaces the agent executable, cmux puts its per-surface agent shim first on `PATH` for the restored process, so the wrapper's own `claude` lookup still finds the hook-injecting shim. A wrapper that ignores `PATH` (an absolute path to the real binary, for example) needs the global fallback instead: `cmux agent hook install claude`.

## `agents.remoteChains.claudeKeychainLogin`

A remote chain is an agent session that a paired device or a peer starts on this Mac. The owner's
approved phone with Full access on starts no remote chain: its chats run as the app's do. A remote
chain's Claude Code runs in the remote chain sandbox, which cannot open the macOS keychain. When this
setting is `true`, acpmux reads this Mac's Claude login (the keychain item
`Claude Code-credentials`) for each remote chain spawn and gives its access token to that Claude
Code by env. The default is `false`: a remote party never causes a keychain read. Then a remote
chain's Claude Code signs in only with a credential in its harness profile env (for example a
long-lived `claude setup-token` token as `CLAUDE_CODE_OAUTH_TOKEN`) or the login shell; without
one, it reports that it is not logged in.

```json
{
  "agents": {
    "remoteChains": { "claudeKeychainLogin": true }
  }
}
```

acpmux reads the key at each spawn. Only the value `true` turns it on; a settings file that
cannot be read keeps it off.

## `agents.memory.*`

Long-term memory shared by the Codex and Claude Code sessions cmux starts, on one or more
machines. With `enabled` set to `true`, every agent session gets the `cmux-agent-memory` MCP
server (`optchat-chief agent-memory mcp`) with `memory_search`, `memory_get` and, unless
`remember` is `false`, `memory_remember`. The index is built from Claude Code project memory
(`~/.claude/projects/*/memory/*.md`), Codex's memories (`~/.codex/memories`), the folders in
`sources`, and the notes agents saved. See the
[cmux-agent-memory skill](../skills/cmux-agent-memory/SKILL.md) for setup on several machines.

```jsonc
{
  "agents": {
    "memory": {
      "enabled": true,
      // The machine that holds the index, as a `cmux remote` route; omit on that machine.
      "owner": "ssh://studio",
      "ownerArgs": ["--no-install"],
      "sources": ["~/Projects/team-notes/decisions"],
      "remember": true
    }
  }
}
```

| Key | Default | Meaning |
| --- | --- | --- |
| `enabled` | `false` | Register the server for the agent sessions cmux starts, and let the Agent Memory app's search use the index. Only `true` turns it on; a settings file that cannot be read keeps it off. |
| `owner` | unset | The route of the machine that owns the index (`ssh://HOST` uses your ssh config; any `cmux remote` route works). Unset: this machine owns it, and a chat that moves from here to another of your machines takes the route back with it (this machine's `remoteDaemon` through the hub carrier, `--via-machine`), so its memory still searches this index. |
| `ownerArgs` | `[]` | Extra `cmux remote rpc` options for that route, such as `--daemon FINGERPRINT` or `--ssh-arg ARG`. |
| `ownerCommand` | unset | The owner's `optchat-chief`, as argv, when it is not in a cmux app bundle, on its `PATH` or in `~/.local/bin`. |
| `remember` | `true` | Whether agents may save notes. `false` hides `memory_remember`. |
| `sources` | `[]` | More folders whose `*.md` files are indexed (`~` expands). |

acpmux reads `enabled` at each spawn and the Mac app at each Agent Memory search; the server
reads the other keys at each call, so a change applies to the next session or call.

## `browser.import.enabled`

Whether cmux offers to bring data over from other browsers.

```json
{
  "browser": { "import": { "enabled": false } }
}
```

- `true` (default): Import from Browser, Import Bookmarks from Browser, Import from Another Browser and Import Cookies from Browser are in the File menu, the palette and the browser's context menus, a browser tab offers an import once, and Settings > Import shows import suggestion cards.
- `false`: those entry points are hidden, the `cmux import`, `cmux browser import-cookies` and `cmux bookmark import-from-browser` commands are refused, and nothing imports by itself: Keep in Sync stops re-reading the other browser's history and a paused import card does not resume.

It covers reading other browsers and apps on this Mac. Importing a file you choose yourself stays: **Import Bookmarks…** (an HTML export) and **Import Passwords from CSV…**. Data already imported stays; **Remove Imported Browser Data** still removes it. Change it in **Settings > Browser > Import** or with `cmux settings set browser.import.enabled false`. An agent cannot change it.

## `media.pictureInPicture.enabled`

Whether cmux offers Picture in Picture for a web page's video.

```json
{
  "media": { "pictureInPicture": { "enabled": false } }
}
```

- `true` (default): the tab's menu and the Now Playing card's menu offer Picture in Picture for a page playing a video, as do the command palette, `cmux media picture-in-picture` and MCP, the card's button and the toolbar media hub's button.
- `false`: none of those offer it, and `cmux media picture-in-picture` answers that it is turned off. A video already floating stays until its window closes.

A site's own video controls (a player's Picture in Picture button, the page's `requestPictureInPicture`) are the page's, not cmux's, and are not affected. Change it in **Settings > Browser > Media** or with `cmux settings set media.pictureInPicture.enabled false`.

## `browser.searchEngine`, `browser.customSearchEngine` and `browser.omnibar.*`

The address bar's search engine and suggestions. Settings > Browser > Address Bar
shows the same keys.

```jsonc
{
  "browser": {
    "searchEngine": "google",
    "customSearchEngine": {
      "search": "https://example.com/search?q=%s",
      "suggest": "https://example.com/suggest?q=%s"
    },
    "omnibar": {
      "remoteSuggestions": true,
      "inlineAutocomplete": true,
      "maxRows": 6,
      "calculator": true,
      "showFullURLs": false,
      "glass": "off",
      "glassTint": "background",
      "glassTintStrength": 0.35,
      "cornerRadius": "theme",
      "shadow": false,
      "backgroundOpacity": 0,
      "height": "density",
      "fontSize": "density"
    }
  }
}
```

- `searchEngine`: `google` (default), `duckduckgo`, `bing`, `brave`, `kagi` or `custom`.
  Each built-in engine also gives search suggestions.
- `customSearchEngine.search`: the search address used when `searchEngine` is `custom`.
  Put `%s` or `{searchTerms}` where the typed text goes. Without one, cmux uses Google.
- `customSearchEngine.suggest`: optional suggest address that answers in the OpenSearch
  suggestions format (`["query", ["suggestion", ...]]`), with the same placeholder.
- `omnibar.remoteSuggestions`: send what you type to the search engine for suggestions.
  Default: `true`. cmux never sends text that reads as an address, a file path, an IP
  address, `localhost` or a `host:port`, or text longer than 2,048 characters. Requests
  start 40 ms after the last keystroke and stop after 800 ms. Private (incognito) windows
  follow this setting over an ephemeral session that keeps no cookies or cache.
- `omnibar.inlineAutocomplete`: complete the typed text to a site's address in the field
  when the text is the start of the host and you typed that address before or visited it
  at least 4 times. Default: `true`.
- `omnibar.maxRows`: suggestion rows shown, `3` to `15`. Default: `6`.
- `omnibar.showFullURLs`: show the whole address, with `https://` and `www.`, when you are not
  editing it (Chrome's "Always Show Full URLs"; the address bar's right-click menu toggles it).
  Default: `false`.
- `omnibar.calculator`: show the answer to arithmetic you type (`+ - * / % ^`,
  parentheses) as a row; arrow to it and press Return to copy the answer. Default: `true`.

- `omnibar.glass`: the address bar's material. `off` (default) draws the flat theme color: a
  step of the theme's text color over the toolbar, stronger on hover; while you edit, the bar
  is the suggestion card's color with a neutral focus ring. `transparent` draws no fill: the
  toolbar shows through, and only the hover lift, the focus ring and the suggestion card draw.
  `regular` is Liquid Glass on macOS 26 and later and a blur before it; `clear` is glass that
  shows more of what is behind the bar. With Reduce Transparency the glass looks draw the flat
  color. Browser tabs and the New Tab page use the same bar.
- `omnibar.glassTint`: the color over the glass (`regular` and `clear` only), from the terminal theme. `background`
  (default) is the theme's background; `accent` is the theme's own accent color, or its
  focus gray when the theme names none; `none` leaves the glass untinted.
- `omnibar.glassTintStrength`: the tint's opacity, `0` to `1`. Default: `0.35`.
- `omnibar.cornerRadius`: `theme` (default, the standard 8 pt bar radius), `capsule` (fully
  round ends), or points from `0` to `16`.
- `omnibar.shadow`: a soft shadow under the glass bar. Default: `false`.
- `omnibar.backgroundOpacity`: how much the flat bar covers a see-through window
  (`background-opacity` below `1`, a background image or window glass), `0` to `1`. At `0`
  (default) the bar is as see-through as the window and only shifts its tone; cmux raises it
  only as far as the bar's text needs to stay readable (4.5:1 over a black or a white desktop).
  `1` makes the bar solid. An opaque window with the theme's toolbar color looks the same at any
  value.
- `omnibar.height`: the address bar's height, `density` (default) or points from `20` to `56`.
  `density` follows `appearance.density`: 28 pt at Compact (the default), Chrome's roomier 34 pt
  at Comfortable, tighter at Ultra-compact and taller at Spacious; the toolbar buttons, their
  icons and the suggestion rows follow the same density. The bar always grows to fit its text, so
  a small height with a large `fontSize` never cuts the address off. A number outside the range
  applies at the nearest end, with a warning.
- `omnibar.fontSize`: the size of the address, the page-info chip's text and the suggestion rows,
  `density` (default) or points from `10` to `24`. `density` is 14 pt at Compact and 15 pt at
  Comfortable, and follows a custom density's `fontSize`. Out-of-range numbers are clamped like
  `height`. Both keys apply live, like the density.

Agents (MCP `settings_set`) may change `inlineAutocomplete`, `maxRows`, `calculator`, `showFullURLs` and the look
keys (`glass`, `glassTint`, `glassTintStrength`, `cornerRadius`, `shadow`, `backgroundOpacity`, `height`,
`fontSize`); the search
engine and remote suggestions decide what leaves the Mac, so only you change them.

## `agentPane.editedFiles.*`

The card in an agent chat that lists the files a turn edited, with Undo and View changes.
Settings > General > Agent Chat shows the same keys.

```jsonc
{
  "agentPane": {
    "editedFiles": {
      "show": "always",
      "maxRows": 5,
      "scope": "turn"
    }
  }
}
```

- `show`: `always` (default) shows the card with its file rows, `collapsed` shows only the
  header (its chevron shows the rows), and `never` shows no card (the turn keeps its plain
  tool rows).
- `maxRows`: file rows shown before "Show N more", `1` to `50`. Default: `5`.
- `scope`: `turn` (default) gives each turn its own card; `session` shows one card for the
  whole chat, at its latest edit.

A value cmux does not know keeps that key's default and is reported as a diagnostic.

## `home.server`

Which server Home's direct messages and group chats use. Settings > Accounts > Messages Server
edits it.

- `"hosted"` (the default): cmux Cloud for this build, with your cmux sign-in.
- `{"selfHosted": "<origin>"}`: your own `cmux-chat-server` (on a Mac mini or a Linux server),
  reached over Tailscale.

```json
{ "home": { "server": "hosted" } }
```

```json
{ "home": { "server": { "selfHosted": "http://mini.tail1234.ts.net:7320" } } }
```

The address is an origin: `http://` or `https://`, a host and an optional port, with no path,
query or user name. Use the server's MagicDNS name (`<name>.<tailnet>.ts.net`) or its Tailscale
address. The session daemon accepts a self-hosted server only when its host is a `*.ts.net` name,
an address in `100.64.0.0/10` or an address in `fd7a:115c:a1e0::/48`, over http or https; it
refuses any other host. No token or password is sent to a self-hosted server: it identifies you by
your Tailscale login, and the cmux Cloud sign-in is not used for it. Plain http is fine on the
tailnet, because WireGuard already encrypts and authenticates the connection.

A value that is neither form falls back to cmux Cloud and shows a settings diagnostic. Agents
cannot change this setting.
