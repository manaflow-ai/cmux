- 2026-11-29 (lane/base-misc-reds-1129): Sidebar-Look: logged after landing, for the owner to review. The checks
  job's sidebar sweep (`342462ca6ee..HEAD`) named these 25 commits on feat-cmux-next run 46286537254 at 173544223f:
  they reached the branch without the owner's record, through pull requests that ran no checks job (it runs on a
  pull request only with the full-ci label). Each line gives the words the commit itself carries, copied, not
  supplied; "quotes no one" means its look has no recorded ask yet. Correct a line in place once reviewed.
  - `4a275a950ac` cmux NEXT sidebar: an empty workspace list draws nothing (no 'No workspaces' hint) (#32781): its message quotes no one.
  - `b7c9441d175` fix(update card): the What's New popover fits its lines; the Ready card is tighter (#34477): its message quotes Leo: "also MAN this looks ugly... stretched out wasted space".
  - `164d65f5c34` cmux-next iOS: + in a workspace offers Screen Sharing: its message quotes User report 2026-11-03: "how can i create a mac screen sharing tab in ios?".
  - `93703fe81dc` Restore the files 164d65f reverted by mistake: its message quotes no one.
  - `4d7e124befc` cmux NEXT sidebar: trailing marks sit the row inset from the fill's end, not 18 pt in (#34872): its message quotes Leo 2026-11-04: "i feel like now we have too much of a gutter on the right in the sidebar proportionally at least given the relative small/compact size of it".
  - `1465a904010` cmux NEXT sidebar: a relaunched Updated card keeps each width's height and reads its notes from disk (partial): its message quotes Leo: "i feel like the restarted after nightly update does too many layout shifts/flicker renderings".
  - `f42a1fbc373` cmux NEXT sidebar: a relaunched Updated card keeps its first frame's height while its notes load (#36248): its message quotes Leo: "i feel like the restarted after nightly update does too many layout shifts/flicker renderings".
  - `4c87db2bfb6` test(sidebar): Projects and Recents layout tests (red: the layout ignores sidebar.groupBy=recents): its message quotes no one.
  - `d2c8d7c3a36` Machines: acpmux owns the link state; the sidebar, pane and web only show it (#38358): its message quotes no one.
  - `204f5c84cb8` cmux NEXT spaces: a closed window's teardown stops its switcher marks (#38346): its trailer: `Sidebar-Look: Leo 2026-10-29, "having windows be switchable in this way"`.
  - `2777af0a78f` chore(next): base autofix at 276632356d3e: its message quotes no one.
  - `fa6dfb6212f` Sidebar: center every row glyph in the icon column so the pin lines up (#42431) (#42450): its message quotes no one.
  - `072e6283caa` sidebar: a new window has the spaces of its space bar in the model at the order-in (#44288): its message quotes no one.
  - `2e2089f3c38` NEXT sidebar: hover close never covers the PR badge, unread dot or error mark (#48363) (#48411): its message quotes no one.
  - `e44335d1f6c` Sidebar: Studio's settled chats, behind sidebar.settleFinished (Rust rule, native fold, Archive Settled Chats): its trailer: `Sidebar-Look: Leo, 2026-11-19: "how about the customizations for claude/codex/[...] aka \"studio\" and the actual functionality and features of them?" With sidebar.settleFinished on, seen finished chats fold into "`.
  - `d19a697e4b3` cmux NEXT: an agent's workspace, space and tab say who made them and why (#46854): its trailer: `Sidebar-Look: Leo, 2026-11-19: "acpmux should expose these a lot better": the workspace hover card of an agent-made workspace names its creator and purpose (plans/cmux-next/sidebar-owner.md).`.
  - `528bc5da63d` Sidebar: fold automatic sessions behind an Automatic (N) row by default (#49506): its trailer: `Sidebar-Look: Leo: "ALSO NEED YALL TO HELP ORGANIZE THIS MF SIDEBAR ... A LOT OF THESE SESSIONS ID IMAGINE DIDNT NECESSSARILY NEED TO SHOW UP ON THE SIDE BY DEFAULT"`.
  - `c3906b92a10` Sidebar: rows drop the stray "N running" line and the task count (#52996): its message quotes no one.
  - `2120a6ce55a` NEXT: no connecting indicators or greyed machines; connect optimistically (#55968): its message quotes Leo: "all the connecting... indicators and the graying out of workspaces, nah let's not do that.".
  - `e5895a372a8` Themes: accent glow, cursor, tab close colors, sidebar header and pane art as theme settings (#45270): its trailer: `Sidebar-Look: Leo, 2026-11-17: "ok i feel like a [character] theme necessarily has to have lots of [character] wallpapers among other flourishes" (a theme's sidebar header picture; unset draws nothing)`.
  - `ea15c10afa5` cmux-next: draw Chief Activity with packed sparkles: its message quotes no one.
  - `b4c05afb05e` Sidebar: a chat's subagents draw no lines under its workspace row (#61149): its message quotes no one.
  - `796a3d4e049` Sidebar: draw a pinned workspace's status on its tile in place, with no list layout (#61774): its message quotes no one.
  - `d6a7107e915` Sidebar: build the row badge's VoiceOver words when they are read (#61610): its message quotes no one.
  - `164d883c207` Sidebar: pinned workspace rows show their pin again (regressed in #52050) (#64286): its message quotes no one.
