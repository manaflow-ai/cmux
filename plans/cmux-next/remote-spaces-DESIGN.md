# Remote Spaces: a Space has a default computer; workspaces may be mixed

Status: design, 2026-12-09. Builds on https://github.com/manaflow-ai/cmux/pull/78366 (a Space
has a Computer: This Mac or an SSH host; Cmd-N there makes the workspace on the host; a
loopback link from a remote pane opens in a cmux Chromium split).

Builds on, and does not replace: `data-model.md` 1 and 3 (sessions, the three layers of
ownership, a space's `default_session_id` and `defaults.cwd`), `remote-localhost.md` (the
loopback forward and the per-machine browser store), `workspace-proxy-DESIGN.md` (port
discovery), `remote-groups-DESIGN.md` (a machine as a sidebar section, health states),
`add-machine-DESIGN.md` (enroll and doctor), `remote-state-ownership.md` (who owns what state
for a workspace on another machine).

## 0. Decisions (Lawrence, 2026-12-09)

| # | Decision |
| --- | --- |
| D1 | A Space has a **default** computer. It is a default for new things, not a lock. Mixed workspaces are allowed. |
| D2 | A Space carries a default computer **and a default folder** on that computer. |
| D3 | In a workspace, a new split, tab or chat starts on **the focused pane's computer**, in the focused pane's folder. The Space default applies only to a new workspace. |
| D4 | A link uses the computer of **the terminal that printed the link**, never the computer of the workspace or of the Space. |
| D5 | In a Space whose default computer is **cmux Cloud**, each new workspace gets **its own new machine** from the Space's environment. |
| D6 | The first connect to an SSH host that has no cmux, or an old one, **asks once per host** before it installs. Later updates of that host are silent. |
| D7 | An agent chat on an SSH host uses **the host's own sign-in**. Nothing is copied from this Mac. With no sign-in on the host, the chat offers Sign In, which runs the login on the host. This is the rule for now; a better one comes later. |
| D8 | Moving a workspace to a Space with another default computer **moves the row only**. No process moves. The row shows a computer mark while it is not on the Space's default. |
| D9 | Build and prove the full flow on an **SSH host first**. Cloud follows on the same code path. |

## 1. The model in five rules

1. **A terminal and a chat run where they were made** and stay there (`data-model.md` 1.2a).
   Only a person's explicit "Re-create on…" starts a new process on another computer.
2. **A workspace's layout has one home** (its home session). A tab of another computer in it
   is a reference (`remote terminal`), drawn by this Mac's app. This is what "mixed" means.
3. **A Space is personal organization** with two defaults: computer (`default_session_id`)
   and folder (`defaults.cwd`, a path on that computer). Both are saved on this Mac's daemon
   and never written to a remote computer.
4. **New things inherit from the nearest source**, in this order: an explicit target in the
   action ("New Terminal on build-box") > the focused pane (computer and folder) > the
   workspace's home > the Space default > This Mac.
5. **A browser is always on this Mac.** Which computer's `localhost` a tab sees is decided by
   where the tab came from (D4), is shown on the tab, and cannot be changed by a page.

Never, in any state: run a thing on This Mac because its computer is offline; open a remote
link in this Mac's `localhost`; copy a credential to another computer without a person's
action.

## 2. Scenarios

Each scenario names the expected result. Section 5 maps them to slices.

### 2.1 Local Space (the default, nothing changes)

- S1. A person who never adds a computer sees no new control except the Computer row in
  Create a Space, which says This Mac.

### 2.2 SSH Space (one long-lived computer, many workspaces)

- S2. **Make it.** Swipe past the last Space or press New Space. Choose a known host or type
  `user@host`. First time on that host: one card asks to install cmux on the host and names
  the folder it writes to (D6). The Space shows `Connecting…`, then its first workspace on
  the host in the default folder.
- S3. **The demo.** In that workspace run `npm run dev`. The terminal prints
  `http://localhost:5173`. Cmd-click opens a Chromium split to the right at
  `http://localhost:5173`, served by the host. The tab shows the computer mark. No port
  opens on this Mac. A second Cmd-click on the same URL selects the open tab.
- S4. **The port mark.** A terminal whose program listens shows `5173 · Open` on its tab
  (`terminal-ports`). A click does what S3's Cmd-click does. The mark goes when the port
  closes.
- S5. **Folder.** Space settings has Folder with a folder browser of the host. Cmd-N starts
  there. Cmd-D starts in the focused pane's folder (D3).
- S6. **Lid closed, then open.** Terminals keep running on the host. On wake the Space shows
  `Reconnecting…` and then the same panes with their scrollback. A dev-server page that was
  open reloads through the forward; a page request while offline shows an error page that
  names the host, never this Mac's `localhost`.
- S7. **Host off.** The Space keeps its rows, dimmed, with `Offline`. Cmd-N is refused with
  "build-box is not connected" and a Reconnect button. Nothing starts on This Mac.
- S8. **Host never answers / wrong host.** Space settings has Computer, which can change the
  computer or set This Mac. Existing workspaces keep their computer (D8); only new ones
  follow.
- S9. **Agent chat.** New Chat in the Space starts the agent on the host in the Space folder.
  With no sign-in on the host the chat shows Sign In. The login runs on the host; its
  callback page (`http://localhost:PORT/callback` on the host) opens in a cmux browser tab
  through the host's forward, so the login completes with no port forward (D7).
- S10. **A program on the host opens a browser.** `gh auth login`, `open http://localhost:3000`
  or a test runner's report: the host's `BROWSER` helper asks the app to open the URL. The
  app opens it as S3 does. Only a person-attended pane may do this; a background program's
  request shows a mark on its tab and waits for a click.
- S11. **Two Macs, one host.** Each Mac shows the host's workspaces live. Each Mac keeps its
  own Spaces, order and groups.

### 2.3 Mixed workspace

- S12. **Edit here, run there.** A local workspace with the repo on this Mac. "New Terminal
  on build-box" (palette, pane `+` menu, CLI `--machine`) adds a build-box terminal as a
  split. Its tab shows the computer mark.
- S13. **Inheritance.** With focus in the build-box pane, Cmd-D and Cmd-T make build-box
  terminals in that pane's folder. With focus in the local pane, they make local ones (D3).
- S14. **Links.** Cmd-click on `localhost:3000` in the build-box pane opens build-box's
  port. The same text in the local pane opens this Mac's port. The two tabs are different
  sites with different cookie stores, and each shows whose `localhost` it is (D4).
- S15. **Typed address.** A new browser tab made from a focused build-box pane uses
  build-box. A browser tab made with no terminal source uses the workspace's home.
  The computer mark in the omnibar is a menu that switches the tab between the computers of
  the workspace; a switch re-makes the tab in the other store.
- S16. **A build farm.** One workspace, three panes on three hosts running the same test.
  Each pane reconnects by itself. One host offline dims one pane only.
- S17. **Compare.** `localhost:3000` of staging-box beside `localhost:3000` of this Mac in
  one workspace.
- S18. **Agent with a remote tool.** A chat on this Mac and a terminal on the GPU host in one
  workspace. The chat's terminal tools act on the chat's own computer unless the person
  names the other pane.
- S19. **Move.** Drag a local workspace into the build-box Space. The row moves, the
  processes stay, the row shows `This Mac` as its computer mark (D8). "Re-create on
  build-box…" is a separate explicit action (same repo and branch, new processes).

### 2.4 Cloud Space (each workspace is its own machine)

- S20. **Make it.** The Computer row offers cmux Cloud with an environment (repository and
  image). The Space needs no machine yet.
- S21. **New workspace = new machine.** Cmd-N shows the workspace at once with `Starting…`,
  then its terminal on a new machine, in the repository folder. Each workspace row shows its
  own machine state (D5).
- S22. **Parallel tasks.** Five workspaces, five machines, five agents on five branches. Each
  `localhost:3000` is its machine's own; five browser splits show five different apps.
- S23. **End of a task.** Archiving or closing the workspace pauses its machine. Reopening
  resumes the machine and the same panes. Deleting the workspace deletes the machine after a
  confirm that names what is lost.
- S24. **Away.** Agents keep working with this Mac asleep. On wake each row shows its state;
  a finished one shows its mark.
- S25. **Mixed with Cloud.** A Cloud workspace may hold a local terminal (S12 in reverse).
  A local workspace may hold a pane on a Cloud machine; that pane does not own the machine's
  life cycle.
- S26. **Not signed in / no credit.** Cmd-N is refused with the reason and the action that
  fixes it. Nothing starts on This Mac.

### 2.5 Spaces together

- S27. A swipe moves between a local Space, an SSH Space and a Cloud Space. Each remembers
  its selected workspace. A Space whose computer is offline still opens at once.
- S28. Space dots show the computer kind when the Space has no icon of its own, and a state
  dot only when the computer needs attention (offline, sign-in needed).
- S29. Every action here has a palette entry, a CLI verb and an MCP action
  (`spaces-overhaul-DESIGN.md`).

## 3. What exists, what is missing

| Piece | State |
| --- | --- |
| Space default computer (SSH), remote Cmd-N, loopback link split, ask before install | #78366; no proof yet against a real host |
| Loopback forward, per-machine browser store, computer mark on the tab (Chromium) | built (`remote-localhost.md`) |
| `terminal-ports` daemon command | built; no app UI uses it |
| Machine sections, health states, reconnect | built (`remote-groups-DESIGN.md`) |
| Change or clear a Space's computer after creation (S8) | missing |
| Space folder on a remote computer, with a folder browser (S5) | `defaults.cwd` exists; no remote picker in Space settings |
| Focused-pane inheritance across computers (S13), "New Terminal on…" (S12) | to check; fill gaps |
| Link computer = printing terminal's computer in a mixed workspace (S14, S15) | #78366 covers remote panes of a remote workspace; mixed case to check |
| Port mark (S4) | missing |
| Host-side open-in-browser helper and Sign In callback (S9, S10) | missing |
| Row computer mark when not on the Space default (S19) | missing |
| Cloud as a Space computer, machine per workspace (S20 to S26) | missing |
| Behavior proof of S2, S3, S6, S7 on a real SSH host | missing |

## 4. Rules for the hard cases

- **Which computer a thing is on is stored with the thing**, never derived from the Space at
  read time. Changing a Space's computer therefore changes nothing that exists.
- **Offline is a state of a pane, a row and a Space**, each from the same link state
  (`MachineRegistry`). No timer polls; reconnect runs on wake, network change, app
  activation and a capped backoff.
- **Install consent (D6)** is saved per host key fingerprint on this Mac. A changed host key
  asks again. An update of an already approved host is silent and shows in Check Machine.
- **Host-requested browser opens (S10)** go app-ward over the control connection as a
  request the app may refuse. The app accepts it only for a URL whose host is a loopback
  name (the page then goes through the forward) or for an http(s) URL from a terminal the
  person typed into in the last minutes; all others wait for a click on the tab's mark. The
  request can never name a computer: the app uses the sender's.
- **Cloud machine life cycle (D5)** belongs to the workspace that created the machine. A pane
  from another workspace on that machine is a guest and never pauses or deletes it. Closing
  the last pane of the owner workspace does not delete the machine; only the workspace's
  archive (pause) and delete (delete, after confirm) do.
- **WebKit tabs** cannot use a remote `localhost` on current macOS
  (`remote-localhost.md` 7). A loopback link from a remote terminal always opens in Chromium.

## 5. Slices

Each slice is its own branch from the #78366 branch and joins one integration branch.
No new unit tests; the proof of a slice is a behavior test at a product boundary (app
control socket against a real daemon, or the GUI lane).

| Slice | Scenarios | Work |
| --- | --- | --- |
| P. Proof on a real SSH host | S2, S3, S6, S7 | a scripted GUI-lane run of the dev build against an SSH host: make the Space, run a dev server, open the link, check the server saw the host's daemon as the peer, drop and restore the link; fix what fails |
| A. Space computer and folder | S5, S8, S28, S29 | Space settings: Computer (change, This Mac), Folder with the host folder browser; palette, CLI, MCP for both; dot icon and state |
| B. Mixed workspaces | S12, S13, S16, S19 | "New Terminal on…", focused-pane inheritance across computers, row computer mark, "Re-create on…" |
| C. Links and ports | S4, S14, S15, S17 | link computer from the printing terminal; port mark from `terminal-ports`; omnibar computer menu |
| H. Host-side opens and Sign In | S9, S10 | `BROWSER` helper on the host, the app-ward open request and its acceptance rule; chat Sign In on the host |
| K. Cloud Space | S20 to S26 | cmux Cloud in the Computer row, machine per workspace, pause on archive, resume, delete with confirm |

Order: P first and alone on the GUI lane, the others in parallel; one integrate and verify
phase at the end.

## 6. Open points

1. The better rule for agent sign-in on a person's own hosts (D7 is "for now").
2. Auto-open the browser split when a dev server starts (today: the mark only, a click opens).
3. A Cloud Space's idle rule: how long a machine of an open workspace stays up with no
   attached client and no running agent.
4. A direct route (not SSH) for a host that is on the person's private network, so the link
   survives sleep and network change without a new SSH session.
