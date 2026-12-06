# What to verify in the integration dev build (2026-12-05)

One dev build holds 74 feat-cmux-next PRs (a few merged since) made for Lawrence's prompts.
Branch `integ/mega-2026-12-05`, rebuilt by `scripts/cmux-next/mega-integration.sh`
from `scripts/cmux-next/mega-integration.prs`. Never merge this branch: each
BIG source PR merges on its own after you OK it. SMALL PRs (bug, test, CI or
copy fixes up to 200 lines, no new UI flow) merge on their own once CI is
green (hq `scripts/cmux_merge_queue.py`); a row marked SMALL needs no OK.

Legend: **Smoke** is the agent's own check of this build on cmux-lawrence-2
(pass, fail or not checked). **No action** means CI or infra only: nothing to
see in the app.

## Top 8 checks (about 10 minutes)

1. **Shift-Return in the chat composer** ([#74302](https://github.com/manaflow-ai/cmux/pull/74302)).
   Type a line, a `>` quote line and a **bold** line, then press Shift-Return,
   Option-Return and Backspace. You should see: each adds a new line or
   deletes, every time, also after you typed with a Japanese/Chinese input.
2. **Cmd-Return steers queued prompts** ([#74358](https://github.com/manaflow-ai/cmux/pull/74358)).
   Start a long Claude turn, queue a second prompt (Return while it runs), then
   press Cmd-Return in the empty composer. You should see: the queued prompt
   goes into the running turn at once (like its row's Steer).
3. **Hover actions stay in reach** ([#74960](https://github.com/manaflow-ai/cmux/pull/74960)).
   Send two messages in a row. Point at the upper one and move down to its
   Copy button. You should see: the row stays up and Copy works; the lower
   message's row does not stay up.
4. **New Tab ranking** ([#75005](https://github.com/manaflow-ai/cmux/pull/75005),
   [#75065](https://github.com/manaflow-ai/cmux/pull/75065)). Press Cmd-T and
   type at once: `~/.local/bin/yab help me get rid of all but the first space`.
   You should see: no letter is lost, the page shows with its tab, Ask is the
   first row and `Open ~/.local/bin/yab` is the next row (no fake `file://` row).
5. **Terminal Cmd-F colors** ([#74155](https://github.com/manaflow-ai/cmux/pull/74155)).
   In a terminal running Claude Code, press Cmd-F and search a word that shows
   many times. You should see: every match black on yellow, the current one
   black on peach.
6. **Restart cmux UI** ([#74152](https://github.com/manaflow-ai/cmux/pull/74152)).
   With an agent turn running in a terminal, press Cmd-Shift-P, run "Restart
   cmux UI". You should see: the app quits and opens again with the same
   windows and tabs; the terminal and the agent turn kept running; no
   first-run sheet.
7. **Opt-Cmd-U unread** ([#74323](https://github.com/manaflow-ai/cmux/pull/74323)).
   In a workspace with 3 tabs, press Opt-Cmd-U twice on one tab. You should
   see: only that tab turns unread (with a ring around its pane), then read
   again; other tabs do not change.
8. **Agent browser tabs** ([#74056](https://github.com/manaflow-ai/cmux/pull/74056),
   [#75041](https://github.com/manaflow-ai/cmux/pull/75041)). Ask an agent to
   open and drive 2 pages. You should see: its tabs stand in one tab group for
   that agent; moving the pointer or scrolling on the page does not take the
   tab from the agent; "Take Over" and "Hand Back" are on the page; a hung page
   has a way out.

## Chat and composer

| PR | What changed | Steps | You should see | Smoke |
|---|---|---|---|---|
| [#74302](https://github.com/manaflow-ai/cmux/pull/74302) | Shift-Return and Backspace work after an input-method composition | Top 8, item 1 | New line and delete every time | not checked |
| [#74358](https://github.com/manaflow-ai/cmux/pull/74358) | Cmd-Return steers queued prompts | Top 8, item 2 | Queued prompt goes into the running turn; Gemini/agy: turn stops for it | not checked |
| [#74960](https://github.com/manaflow-ai/cmux/pull/74960) | Hover action row stays in reach | Top 8, item 3 | Copy reachable; no stuck row on the other message | not checked |
| [#74194](https://github.com/manaflow-ai/cmux/pull/74194) | Model menu search is fast | Open the composer's model menu, type `opus` | Every letter shows as you type; rows filter at once | not checked |
| [#74904](https://github.com/manaflow-ai/cmux/pull/74904) | No catalog work on each composer render | Open the model picker once, type `opus`, close it, then type a long prompt | Composer keys stay fast after the picker was open | not checked |
| [#74976](https://github.com/manaflow-ai/cmux/pull/74976) | One shared fuzzy list search; the model picker uses it | Model menu: type `op4`, `gpt5`, a typo like `sonet` | Good fuzzy matches, same order each time | not checked |
| [#74357](https://github.com/manaflow-ai/cmux/pull/74357) | Markdown front matter is a key/value table | Open a `.md` file with YAML front matter (title, tags list, date) in rich view | Compact table, title row bold, list as chips, rounded corners | not checked |
| [#74828](https://github.com/manaflow-ai/cmux/pull/74828) | Inline video in agent chats | In an agent chat, ask for a PR clip (`raw.githubusercontent.com` .mp4), then a clip from another site; make the message narrow | The PR clip shows its first frame and length and plays on click; the other site's clip is a compact "Load video" row that loads nothing until clicked and stays readable in a narrow message | not checked |
| [#75384](https://github.com/manaflow-ai/cmux/pull/75384) | Videos in the Chief pane (Home) too, stacked on #74828 (a1470) | In Chief chat, ask for a PR clip, then a clip from another site | The PR clip shows its first frame with "0:10" and plays on click. The other site's clip shows as a "Load Video" card and makes no request until it is clicked | not checked |
| [#75104](https://github.com/manaflow-ai/cmux/pull/75104) + [#75325](https://github.com/manaflow-ai/cmux/pull/75325) | A long message shows its text in its thread view; thread root and folds stay in sync across panes (CMUX-2276) | Open Chief chat in two panes; send a 120+ line message; click "Show all N lines" in one pane; open the thread in one pane and click the band in the other | Both panes expand; the other pane's top line stays put; the thread copy stays in sync | not checked |
| [#74977](https://github.com/manaflow-ai/cmux/pull/74977) | No "Take a tour of this repo" offer | Start a new chat in a folder no chat used | No tour offer under the composer | not checked |
| [#75005](https://github.com/manaflow-ai/cmux/pull/75005) | New Tab: a sentence that starts with a path asks first | Top 8, item 4 | Ask first, Open row second | not checked |
| [#75065](https://github.com/manaflow-ai/cmux/pull/75065) | New Tab shows with its tab; a key typed right after Cmd-T is kept (draft) | Cmd-T on a pane, type at once | Body never shows the old tab or empty; first key kept | not checked |
| [#74801](https://github.com/manaflow-ai/cmux/pull/74801) | Extensions: `effect.sparks` can draw text beside the cursor (draft) | With cmux-power-mode installed, type fast in a terminal | A combo number next to the cursor | not checked |

## Browser

| PR | What changed | Steps | You should see | Smoke |
|---|---|---|---|---|
| [#74056](https://github.com/manaflow-ai/cmux/pull/74056) | Agent tab takeover: your input never takes the tab; Take Over / Hand Back on the page | In a terminal: `cmux browser <tab> click <selector> --agent Claude`, then move/scroll on the page; click Take Over, then Hand Back | Agent keeps the tab while you move; dim and card on Take Over; Hand Back returns it | not checked |
| [#75041](https://github.com/manaflow-ai/cmux/pull/75041) | Each agent's tabs in their own tab group; a way out of a hung page | Ask an agent to open 2 pages; open a page that hangs (`while(true){}` in DevTools) | One group per agent per pane; hung page shows a way out (reload/close) | not checked |
| [#74452](https://github.com/manaflow-ai/cmux/pull/74452) | Popup and JS-dialog prompts of an agent-driven tab go to the agent | In an agent's browser REPL, open a popup with `window.open(...)`; the popup calls `alert('x')`; then call `page.dialog()` | No alert on your screen; `page.dialog()` returns it with `popup: true` | not checked |
| [#74472](https://github.com/manaflow-ai/cmux/pull/74472) | Home rule `app_links_unclaimed` (CMUX-1250 step A) | No action (daemon rule; works with base #74406) | Agents still reach the browser after Restart cmux UI | not checked |
| [#74140](https://github.com/manaflow-ai/cmux/pull/74140) | Shift-drag a link into a split, with the "Hold Shift" hint | Drag a link from a page; hold Shift; drop on a pane edge | Hint shows; drop opens the link in a new split; drags without Shift still reach the page | not checked |
| [#74713](https://github.com/manaflow-ai/cmux/pull/74713) | CEF pinned to cef-157.0.0-cmux.64 (fewer idle browser wakes) | Leave 5 browser tabs open and idle; look at cmux in Activity Monitor (Energy) | Browser pages work as before; idle wakes low | not checked |

## Tabs, sidebar, panes and layout

| PR | What changed | Steps | You should see | Smoke |
|---|---|---|---|---|
| [#74323](https://github.com/manaflow-ai/cmux/pull/74323) | Opt-Cmd-U toggles unread on the active tab only | Top 8, item 7 | Only that tab; ring around the pane | not checked |
| [#74371](https://github.com/manaflow-ai/cmux/pull/74371) | Sidebar favicon fits its icon column | Open Gmail and a pinned workspace with a page | The Gmail M is no wider than other icons; full gap before the title | not checked |
| [#75022](https://github.com/manaflow-ai/cmux/pull/75022) | Ten tab/workspace color styles behind a Debug switch (draft) | Debug Settings > Sidebar and Window > Tab/Workspace Color Style; color a few workspaces and tabs; try each style | Pick the one you like; the PR keeps only it | not checked |
| [#75045](https://github.com/manaflow-ai/cmux/pull/75045) | Chief makes no "Chief's workspaces" group | Ask Chief to start a subagent | Its workspace is a normal row at the top, below pinned rows | not checked |
| [#74162](https://github.com/manaflow-ai/cmux/pull/74162) | Column strip always fills the screen | Make 3 columns; drag a column edge to make it narrow | No empty space after the last column | not checked |
| [#74341](https://github.com/manaflow-ai/cmux/pull/74341) | Strip reveal reads where the scroll area's camera rests | With scroll areas on, move focus to a pane off screen | Pane comes fully into view, not cut at the edge | not checked |
| [#74432](https://github.com/manaflow-ai/cmux/pull/74432) | Ctrl-Shift-H/J/K/L move the focused pane's edge on that side outward | In a split, focus the right pane, press Ctrl-Shift-H | The right pane grows to the left; only its neighbour shrinks | not checked |
| [#74609](https://github.com/manaflow-ai/cmux/pull/74609) | Zoom hides panes but keeps focus history (draft) | Zoom a pane (Toggle Pane Zoom), Cmd-W it | Focus goes to the pane you used last, not the first pane | not checked |
| [#75064](https://github.com/manaflow-ai/cmux/pull/75064) | Pane motion: one picture at each point during close, split, unzoom (draft) | Close a pane beside a page; split; unzoom | No double picture, no jump to the end place | not checked |
| [#75368](https://github.com/manaflow-ai/cmux/pull/75368) | Screens bulk select | In a workspace with 4+ screens: click one, Shift-click another, Cmd-click a third; right-click a selected one; try Close, Pin, Color, Move to New Workspace; drag one selected screen; press Esc | Selected screens get the soft selected fill; the menu says Close Screens, Pin Screens, Move Screens to New Workspace; Close closes exactly the selected ones; Pin, Color and Move act on all; dragging one moves all; Esc clears the selection | not checked |

## Menus and palette

| PR | What changed | Steps | You should see | Smoke |
|---|---|---|---|---|
| [#74143](https://github.com/manaflow-ai/cmux/pull/74143) | Menu styles: Debug switch across 9 looks (draft, do not merge) | Debug menu > Menu Style; open right-click menus and submenus with each | Pick a style; macOS-like dismiss | not checked |
| [#74148](https://github.com/manaflow-ai/cmux/pull/74148) | "Point at Element" is in no menu | Right-click a chat message, empty chat space, composer; open "…" menus | No "Point at Element" row | not checked |
| [#74149](https://github.com/manaflow-ai/cmux/pull/74149) | One "Appearance ▸" row in the chat menu | Right-click empty chat space | One Appearance row: Change Background…, Follow Desktop Wallpaper, theme | not checked |
| [#74271](https://github.com/manaflow-ai/cmux/pull/74271) | Menu bar menu drops "Message the Chief" and "Start Agent…" | Click the cmux menu bar icon | Neither row is there | not checked |
| [#74916](https://github.com/manaflow-ai/cmux/pull/74916) | Tooltips and menu rows show each action's key as bound now (a1479) | Hover the sidebar +; right-click a tab; set `newTab` to ⇧⌘K in keybindings.json, then hover + and open File | "New Workspace ⌘N" on hover; each menu row shows its key; after the rebind both the + and File > New Workspace show ⇧⌘K, no restart | not checked |
| [#74767](https://github.com/manaflow-ai/cmux/pull/74767) | Holding Cmd shows Ctrl hints; Go Back/Forward lose Ctrl-minus | Hold Cmd | Sidebar ⌘1…9 and tab strip ⌃1…9 chips both show | not checked |
| [#74171](https://github.com/manaflow-ai/cmux/pull/74171) + [#74170](https://github.com/manaflow-ai/cmux/pull/74170) | Palette: "top" is Move Workspace to Top, "pin" is Pin Workspace; toggles name the change | Cmd-Shift-P, type `top`, then `pin` | "Move Workspace to Top" first; "Pin Workspace" or "Unpin Workspace" (no "Add to Top/Remove from Top") | not checked |
| [#74152](https://github.com/manaflow-ai/cmux/pull/74152) | Restart cmux UI | Top 8, item 6 | Same windows, terminals and turns live | not checked |

## Settings

| PR | What changed | Steps | You should see | Smoke |
|---|---|---|---|---|
| [#74176](https://github.com/manaflow-ai/cmux/pull/74176) | One smooth toggle motion | Flip any Settings switch on and off | Knob and color move together (~180 ms), no dim pause, no snap | not checked |
| [#74441](https://github.com/manaflow-ai/cmux/pull/74441) | Glisse Liquid Glass switches, sliders, segmented controls, pop-ups (MIT, vendored) | Open Settings; use a switch, slider, segmented control, pop-up | Liquid Glass look on all of them | not checked |
| [#74622](https://github.com/manaflow-ai/cmux/pull/74622) | Settings search work stays in the sidebar | Type in Settings search fast | The page beside it does not flash or restyle | not checked |
| [#74181](https://github.com/manaflow-ai/cmux/pull/74181) | Crash reports on by default for a cmux team member's NIGHTLY (draft; privacy decision on #13742) | Settings > Privacy | Row "Send crash reports" On for a team NIGHTLY; Off elsewhere | not checked |
| [#74230](https://github.com/manaflow-ai/cmux/pull/74230) | Memory pressure toast: cmux's own memory vs programs it runs | Only shows under memory pressure; no action unless you see it | Toast names cmux's own memory apart from builds/servers | not checked |

## Terminal and PTY

| PR | What changed | Steps | You should see | Smoke |
|---|---|---|---|---|
| [#74155](https://github.com/manaflow-ai/cmux/pull/74155) | Cmd-F colors every match like Ghostty | Top 8, item 5 | Yellow matches, peach current | not checked |
| [#74882](https://github.com/manaflow-ai/cmux/pull/74882) | An ended terminal gives back its PTY at once (PTY leak) | Open and `exit` 20 terminals; run `ls /dev/ttys* \| wc -l` before and after | Count goes back down | not checked |
| [#74889](https://github.com/manaflow-ai/cmux/pull/74889) | No free PTY: the tab stays and says why (a1477) | Quit this build, start it with `CMUX_NEXT_HOLDER_TEST_OPENPTY_FAILURES=1000` and open a terminal; then again with `=4` | With 1000 the tab says "This Mac is out of terminals". With 4 the shell starts by itself within a few seconds | not checked |
| [#74367](https://github.com/manaflow-ai/cmux/pull/74367) | macOS 14.0: session daemon no longer stops when a hook ends | Only on a macOS 14.0 Mac: run an agent with hooks | Daemon stays up | no action on macOS 26 |

## CLI, daemons, Chief, vault, iOS

| PR | What changed | Steps | You should see | Smoke |
|---|---|---|---|---|
| [#74327](https://github.com/manaflow-ai/cmux/pull/74327) | Hook installer wires only the events cmux reads (Claude 27→12) | `cmux agent hook install`, then look at `~/.claude/settings.json` hooks | 12 Claude events; sidebar status still updates | not checked |
| [#74158](https://github.com/manaflow-ai/cmux/pull/74158) | Agents do not get a Chief turn's `CMUX_CALLER_HOME_CHAT` | Start an agent in a Cmd-N workspace; ask it to open a page | The page opens in its own workspace, not beside Home | not checked |
| [#74492](https://github.com/manaflow-ai/cmux/pull/74492) | No compaction loop on 429 | No action (only under gateway 429s) | No repeated "compacting" every 5 min | no action |
| [#74764](https://github.com/manaflow-ai/cmux/pull/74764) | Chief sessions ask for the interactive gateway class | No action | — | no action |
| [#75059](https://github.com/manaflow-ai/cmux/pull/75059) | Chief voice: route first, short replies, status by theme, names not numbers | Ask Chief "status" | Short replies grouped by theme, names not ids | not checked |
| [#75438](https://github.com/manaflow-ai/cmux/pull/75438) | Chief replies like a person, stacked on #75059 (a1498) | Ask Chief a few questions, including one about several PRs | Each reply is one line of about 12 words, with named links, not PR numbers. A reply draft with 2 or more PR numbers or shas, or more than 30 words, comes back once to be cut | not checked |
| [#74909](https://github.com/manaflow-ai/cmux/pull/74909) + [#75037](https://github.com/manaflow-ai/cmux/pull/75037) | iOS Chief history: cheaper daemon pages, compressed pages, open in 3 trips | Open Chief history on a phone paired with this Mac (phone build: tag `ios-chat-both-v6`) | The first page shows quickly; full history scrolls smoothly | needs the phone |
| [#75328](https://github.com/manaflow-ai/cmux/pull/75328) | iOS Chief: the first page comes in the opening write (stacked on #75037) | Open Chief history on a paired phone | The first page shows faster than before (2 round trips, not 3); history still scrolls fully | not checked |
| [#74948](https://github.com/manaflow-ai/cmux/pull/74948) | Vault: post-quantum device wraps (ML-KEM-1024 + P-384) | Unlock the vault with Touch ID; read a secret | Works as before; device key is vault-v2 | not checked |
| [#75100](https://github.com/manaflow-ai/cmux/pull/75100) | Host budget warns before launchd's Mach port table fills | No action (warns only near the limit) | — | no action |
| [#75088](https://github.com/manaflow-ai/cmux/pull/75088) | agy tabs resume after a power loss (draft) | Start an agy tab, quit cmux hard (Activity Monitor > Force Quit), open it again | The agy tab resumes its session | not checked |
| [#75272](https://github.com/manaflow-ai/cmux/pull/75272) | `cmux cloud exec --timeout-ms` up to 5 minutes | `cmux cloud exec --timeout-ms 200000 -- sleep 150` on a Cloud machine | It waits and ends with exit 0, not a 60 s timeout | not checked |
| [#75207](https://github.com/manaflow-ai/cmux/pull/75207) + [#75225](https://github.com/manaflow-ai/cmux/pull/75225) | Hybrid Ed25519 + ML-DSA-87 signed envelopes with a one-way ratchet; cmux-tui clients offer X25519MLKEM768 (a1490) | Check for updates; let the remote config fetch run; feed a payload with only the classical signature after the ratchet was seen; open a tui connection | Update and remote-config fetch still work; the classical-only payload is refused once the ratchet was seen; the tui connection negotiates X25519MLKEM768 | not checked |
| [#75407](https://github.com/manaflow-ai/cmux/pull/75407) | iPhone and Mac link: ML-KEM-1024 WireGuard key and PQ TLS (stacked on #75225) | Pair the phone with this Mac and open a workspace on the phone | The link connects and works as before (terminal, Chief); the phone's TLS negotiates X25519MLKEM768 | not checked |
| [#73387](https://github.com/manaflow-ai/cmux/pull/73387) | Agent hook refuses copying a whole checkout into /tmp | No action (agent guard) | — | no action |

## Fleet and CI only (no action)

[#74320](https://github.com/manaflow-ai/cmux/pull/74320), [#74144](https://github.com/manaflow-ai/cmux/pull/74144) (app build fix, Cloud refusal text),
[#74360](https://github.com/manaflow-ai/cmux/pull/74360), [#74880](https://github.com/manaflow-ai/cmux/pull/74880),
[#74146](https://github.com/manaflow-ai/cmux/pull/74146), [#74618](https://github.com/manaflow-ai/cmux/pull/74618),
[#74623](https://github.com/manaflow-ai/cmux/pull/74623), [#74628](https://github.com/manaflow-ai/cmux/pull/74628),
[#74178](https://github.com/manaflow-ai/cmux/pull/74178), [#74669](https://github.com/manaflow-ai/cmux/pull/74669) (chat link click test), [#74946](https://github.com/manaflow-ai/cmux/pull/74946).

## Not in this build

| PR | Why |
|---|---|
| [#74444](https://github.com/manaflow-ai/cmux/pull/74444), [#74620](https://github.com/manaflow-ai/cmux/pull/74620), [#74627](https://github.com/manaflow-ai/cmux/pull/74627), [#74865](https://github.com/manaflow-ai/cmux/pull/74865) | Based on `main`, not feat-cmux-next |
| [#74406](https://github.com/manaflow-ai/cmux/pull/74406), [#74461](https://github.com/manaflow-ai/cmux/pull/74461), [#74188](https://github.com/manaflow-ai/cmux/pull/74188), [#74610](https://github.com/manaflow-ai/cmux/pull/74610) | Already merged into feat-cmux-next (in this build through the base) |
| [#74451](https://github.com/manaflow-ai/cmux/pull/74451) | CEF cmux.63 pin, replaced by [#74713](https://github.com/manaflow-ai/cmux/pull/74713) (cmux.64), the best of the idle-CPU trio |
| [#74538](https://github.com/manaflow-ai/cmux/pull/74538) | Busy-watchdog experiment beside #74713 |
| [#74830](https://github.com/manaflow-ai/cmux/pull/74830) | `cmux feedback` CLI: the base now has its own `cmux feedback` (#74825); they clash in `cli/feedback.rs`; its owner must fold it in |
| [#74326](https://github.com/manaflow-ai/cmux/pull/74326) | Column scroll focus move: the base landed its own pane reveal in the same function; needs a rebase by its owner |
| [#73264](https://github.com/manaflow-ai/cmux/pull/73264), [#73308](https://github.com/manaflow-ai/cmux/pull/73308), [#73265](https://github.com/manaflow-ai/cmux/pull/73265) | Cloud VM image only, not in the app |
| [#73293](https://github.com/manaflow-ai/cmux/pull/73293) | CI pin only, conflicts with the base |
| [#74289](https://github.com/manaflow-ai/cmux/pull/74289), [#74322](https://github.com/manaflow-ai/cmux/pull/74322), [#74314](https://github.com/manaflow-ai/cmux/pull/74314), [#74256](https://github.com/manaflow-ai/cmux/pull/74256) | Broad hardening drafts (111-400 files), nothing to see, conflict with the base |
| [#75366](https://github.com/manaflow-ai/cmux/pull/75366) | Close-key rule, Rust step A (no effect alone) | Covered by #75361 below | Same as #75361 | not checked |
| [#75361](https://github.com/manaflow-ai/cmux/pull/75361) | Cmd-W and Shift-Cmd-W close a window that has only its Chief left | Open a new window, close every tab except Chief, press Cmd-W; repeat with Shift-Cmd-W | The window closes. In a window with other tabs, Cmd-W still closes only the current tab | not checked |
| [#75354](https://github.com/manaflow-ai/cmux/pull/75354) | One glass tint painter for rows, tabs and screens | Color a workspace, a screen and a tab group | They look exactly as before (no pixel change); a colored tab uses the same tint | not checked |
| [#75311](https://github.com/manaflow-ai/cmux/pull/75311) | Antigravity logo and tool icons (a1492; defaults picked: bare mark style, the Gemini picker tab uses the Antigravity logo) | Type @ in a chat box, in light and dark; open an Antigravity chat and the model picker | Computer Use and Browser Use are a blue cursor and a globe with no tile. Antigravity tabs and the Gemini tab of the model picker show the Antigravity arch | not checked |
| [#75413](https://github.com/manaflow-ai/cmux/pull/75413) | Plugins: one tool definition for the Mac and Cloud | From this build's checkout run `cmux ext dev examples/extensions/text-stats`, then the palette command "Text Stats: Count Words in Workspace Titles" | A notification "N words in M workspace titles"; `cmux apps run local/text-stats count --text "two words"` answers words 2, lines 1, characters 9 | not checked |
| [#75457](https://github.com/manaflow-ai/cmux/pull/75457) | Markdown tabs are named by their content (a1500) | Open in one pane: a Markdown file with an H1, one without, and two README.md files from different folders. Quit (keep sessions) and reopen. Edit the H1 in an open tab. Hover a tab | Tabs read the H1, the file name, and "README.md — <folder>" (before: all read "Markdown" after a relaunch). The same names (and the selected tab) come back after reopening. The name follows the H1 edit. The hover card shows the full path | not checked |
| [#75451](https://github.com/manaflow-ai/cmux/pull/75451) | A "New" bar above the first unseen reply (a1497) | Cmd-Shift-P "Unread Bar"; send a long prompt in an agent chat, switch workspace and come back; in Home switch away while Chief answers and come back; scroll up in an answering chat; switch bar styles with a chat open | 5 rows (Quiet line default, Centered label, Count and time, Pill only, Today's) with a checkmark. The chat opens at the New bar above the first unseen reply. Quiet line draws the bar, Today's draws nothing. "Jump to latest" reads "1 new message", "2 new messages" and the view does not move. The bar changes at once | not checked |
| [#75493](https://github.com/manaflow-ai/cmux/pull/75493) | One-time codes from Messages fill browser code fields (a1504) | Open `Packages/macOS/CmuxNext/Tests/CmuxNextBrowserTests/Pages/one-time-code.html` from this branch in a WebKit tab and a Chromium tab. Send yourself "Your verification code is 482913". Click the one-time-code field, then the code; then the six boxes; then Promo, Email, Search, Name, M.I.; then a terminal and the palette | "482913 From Messages" shows under the field (before: nothing). A click fills 482913 and does not submit. The six boxes get one digit each. The other fields, the terminal and the palette show no list | not checked |
