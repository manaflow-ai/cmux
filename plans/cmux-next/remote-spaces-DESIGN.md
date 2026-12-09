# Remote Spaces: a Space has a default computer; workspaces may be mixed

Status: design, 2026-12-09, revision 2. Builds on https://github.com/manaflow-ai/cmux/pull/78366 (a Space
has a Computer: This Mac or an SSH host; Cmd-N there makes the workspace on the host; a
loopback link from a remote pane opens in a cmux Chromium split).

This design is made from first principles (Lawrence, 2026-12-09: no older plan is a basis).
Evidence is the scenarios below, the code, and measurements. Where an older plan file says
something else, this file wins.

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
| D10 | Hosts are **macOS, Linux and Windows**. Each is proved on a real machine. |
| D11 | **One transport.** No peer-to-peer library with third-party relays in the daemon; the existing one is removed. The design must fit locked-down company networks (section 4). |
| D12 | Enrollment: **SSH once, then device keys.** A host with no SSH server shows a one-time code. |
| D14 | **Recovery and feel**: a remote computer must feel like this one; terminals persist through every failure. Budgets in 4.8. |
| D15 | Every slice is proved **end to end for terminals, browsers and chats**, all three (7.1). |
| D13 | A browser tab's `localhost` requests enter the session **inside the browser engine**. No listening port on this Mac. |

## 1. The model in five rules

1. **A terminal and a chat run where they were made** and stay there.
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
- S29. Every action here has a palette entry, a CLI verb and an MCP action.

## 3. Constraints from where people work

A design that works only on a home network is not adoptable. The limits that decide it:

| Where | What is true there |
| --- | --- |
| Company laptop to company server | The approved path is SSH, often through a bastion, with short-lived certificates or hardware keys. Outbound UDP is blocked. New listening ports on a server need a change request. Traffic to a third party's relay breaks data rules. |
| Company laptop on a web proxy | Only HTTPS on port 443 leaves, through a proxy that may inspect TLS. |
| Managed devices | An administrator must be able to turn remote access off, or limit how it connects, in a way a user cannot override. Security tools flag unknown listeners and unknown long-lived processes. |
| Home, laptop to a desktop or a mini | Both behind NAT, no SSH from outside, often a private mesh network. |
| Cloud machine | No inbound route at all; only the machine's outbound connection to the service. |
| Windows host | Often no SSH server. No Unix sockets in old builds, different service model. |
| Any | Laptops sleep and change networks many times a day. A terminal must not die and a dev-server page must not hang because of it. |

So: no dependence on UDP, on hole punching, on a relay someone else runs, on an account, on
an inbound port, or on a specific private-network product. Each of those may make a path
faster; none may be required.

## 4. Transport: one session, any carrier

### 4.1 The split

Two layers with one job each.

- **Session** (ours, one implementation in Rust, same on macOS, Linux, Windows): an
  end-to-end encrypted, authenticated, multiplexed, resumable connection between one client
  device key and one host device key.
- **Carrier**: any ordered byte pipe. It adds reach. It is never trusted: a carrier sees only
  ciphertext and cannot read, change or inject session data.

Because trust is in the session, the same host can be reached by a company-approved path
and by a relay with exactly the same rights and the same audit record.

### 4.2 Session

| Property | Rule |
| --- | --- |
| Keys | Each install has one device key pair, made on the device and never exported (in the platform key store where one exists). A host keeps a list of client keys it admits; a client keeps the host key it enrolled. |
| Handshake | Mutual authentication of the two static keys with forward secrecy (a standard Noise pattern; the workspace already carries a Noise library). The host answers nothing but a fixed refusal to an unknown key. |
| Streams | Typed, flow-controlled binary streams: control, one per terminal, one per forwarded TCP connection, file transfer. Interactive streams (keys, terminal output) are scheduled before bulk streams. No text encoding of payload bytes. |
| Resume | The session outlives its carrier. Each side numbers and acknowledges stream data and keeps what is not acknowledged, within a byte budget. After a carrier drop the client connects on any carrier, proves the same key, and both sides continue from the acknowledged point. A terminal attach, a running command, and an open forwarded connection survive a sleep or a network change. When the budget is exceeded or the host restarted, the session reports a clean reset and streams reattach from host state. |
| Liveness | Driven by carrier events and operating system network-change and wake notifications. No polling timer. |
| Versions | Capabilities are exchanged in the handshake; each side keeps working with an older peer for the capabilities both have. |

### 4.3 Carriers

| Carrier | For | Needs | Notes |
| --- | --- | --- | --- |
| **SSH** | company servers, any machine you can `ssh` to | the person's own `ssh` and its config (bastions, certificates, hardware keys) | no new port, no listener, nothing new for a firewall to allow. The remote end is the host's cmux started by the SSH login. Always available; the enrollment path. |
| **Direct** | same LAN, VPN, private mesh network | the host listens on TCP on addresses the person named | off by default; bound to named interfaces only, never to all; one TCP port; works where UDP is blocked. |
| **Relay** | NAT both sides, Cloud machines, web proxies | both ends make an outbound HTTPS WebSocket on port 443 to a relay | passes web proxies and TLS inspection because the session inside is end-to-end. A company may run its own relay; the relay is one small stateless program. No relay is used unless configured; there is no default relay for now. |

The client keeps an ordered list of routes per host and uses the first that answers; a
better route found later takes over at a resume point with no visible change. A route is
data (kind and address), so an administrator can pin it.

Removed over time, because the session over these three carriers covers them: the
peer-to-peer library and its relays, the userspace WireGuard overlay as a transport, the
separate private-mesh host listener protocol, text-framed stream forwarding, and any path
that needs UDP. Each removal is its own change after the session carries its traffic.

### 4.4 Enrollment (D12)

1. **By SSH.** The first connect runs over the person's SSH login. After the one consent
   (D6) cmux installs itself on the host for that user, and the two sides exchange device
   public keys inside the SSH channel. SSH has already proved who the person is on that
   host. From then on any carrier works by key.
2. **By code.** For a host with no SSH server: the person runs one command on the host; it
   shows a short one-time code that expires in minutes; the person types it on the client.
   The code authenticates the key exchange and is useless afterwards.
3. **Cloud machines** are enrolled by the service that created them, for the account that
   owns them.

Removing a host or a client deletes its key on the other side at once. A host lists its
admitted client keys with their last use.

### 4.5 Private mesh networks (for example Tailscale)

What a mesh network gives is reach and names; we use both and require neither.

- **A path.** A host on a mesh network may listen for the Direct carrier on its mesh address
  only. Reach then needs no SSH server and survives a move between networks.
- **A machine list.** The Computer row offers the person's own mesh machines, and marks the
  ones that already run cmux.
- **Enrollment proof, opt-in on the host.** A host may accept "the mesh network says this
  caller is the machine's owner" as the proof for step 4.4, in place of the SSH login or the
  code. Default: owner only, never a tagged or shared-in device, never anyone else on the
  network without an explicit allow. After enrollment trust is the device key; the mesh
  identity is checked in addition on that carrier, not instead.
- **No anonymous listener.** There is no flag that admits a caller with no key.
- **No embedded mesh node in the daemon.** It would bring a second toolchain and a second
  key store into every build for a case SSH and the relay already cover. A machine without
  the mesh client installed uses SSH or the relay.
- A bare host name tries its routes in a fixed order and remembers the one that worked.

### 4.6 Administrator policy

One policy file per machine, readable by all and writable only by the administrator, plus
the platform's managed-settings channel (configuration profile on macOS, policy registry on
Windows). Keys: remote access on or off; carriers allowed; relay addresses allowed;
enrollment by code and by mesh identity on or off; minimum version. Where several sources
set a key, the strictest value wins. An unreadable or wrongly owned policy turns every
controlled feature off. A refusal names the feature and who manages the device. No flag,
environment variable or user setting can point cmux at another policy. A status command
prints each feature as allowed or locked and why.

### 4.7 What runs on a host

One user-level program, started on demand by the first connect and kept by the user's
service manager (launchd agent, systemd user unit, a per-user task on Windows). No root, no
system service, no kernel part, no open port unless the Direct carrier is turned on. It
keeps terminals alive across its own update and restart on every host operating system;
where an operating system cannot do that yet, the Space says so before the person relies on
it.

### 4.8 Recovery and feel: a remote computer must feel like this one (D14)

Lawrence, 2026-12-09: connection recovery and terminal persistence must be very good, and a
remote computer must feel like localhost. These are budgets that each release is measured
against on real macOS, Linux and Windows hosts, at 5 ms, 70 ms and 250 ms round trip.

**Nothing is lost.**

| Event | Result |
| --- | --- |
| Carrier drop of any length, sleep for days, network change, client app quit or crash, client update | every terminal, its program and its full scrollback are there on return; forwarded connections continue while the resend budget holds, else end cleanly and the page reloads by itself |
| Host cmux update or crash | terminals and their programs keep running (each terminal is held outside the process that updates); the client reattaches without a person's action |
| Host reboot | the Space, its workspaces, layout, folders, titles and scrollback come back; programs that declared how to resume are resumed; the others show what ran and offer to run it again |

**Recovery is fast and quiet.**

| Measure | Budget |
| --- | --- |
| Usable terminal after the network returns or the lid opens | under 1 s on a route that still works; under 3 s when a new route is needed |
| Detection of a dead carrier | from operating system network and wake events at once; a silent path within 2 round trips plus 1 s by in-band acknowledgement, not by a timer poll |
| Break shorter than 2 s | no visible change at all; typed keys are queued and sent |
| Longer break | the pane stays readable and scrollable from the client's copy; a quiet mark names the state; typed input is held and shown as pending up to a small limit, never dropped silently, never sent after a reset without the person seeing it |
| Reconnect attempts | on events and capped backoff, on every known route in parallel; never a modal, never a focus change |

**It feels local.**

| Action | Budget |
| --- | --- |
| New split, tab, workspace on a remote computer | the pane is on screen in one frame, before the host answers; the shell prompt arrives when the host is ready |
| Key to glyph | at most one round trip plus 5 ms; above 30 ms round trip, printable keys and editing keys are shown at once by local prediction and corrected by the host's output, and are never predicted where echo is off (passwords) |
| Scroll, search, select, copy in scrollback | local, zero round trips, also while offline |
| Resize | local reflow at once; the host follows |
| Switch to a Space or workspace of a remote computer | drawn at once from the client's copy, live within the reconnect budget |
| Open a file, a folder list, a git status in the sidebar | from a cache with a change feed; no spinner for something seen before |
| Dev-server page through the forward | within 10 % of a direct connection's time on the same path, and interactive traffic is never delayed by it |
| Clipboard, links, notifications, drag and drop of a file, open-in-editor | behave as for a local terminal; a dropped file is sent to the host |

The client therefore keeps, per remote terminal, a copy of the screen and scrollback that it
can draw and search without the host, and the session carries terminal state as resumable
streams with their own acknowledgement, so reattach sends only what the client lacks.

## 5. Browser path (D13)

- cmux's Chromium build asks the app, per tab, where a loopback request goes. For a tab of a
  remote computer the request body and response ride a session stream to the host, which
  connects to its own loopback. No proxy port, no listener, nothing another local process
  can reach, and the first request of a new store cannot miss the route.
- The rule that picks the computer is D4. A page cannot choose or change it.
- Only literal loopback names route to the computer. A public name that resolves to a
  loopback address is refused on both ends. A remote computer's page cannot reach this Mac's
  loopback or private networks.
- One cookie and storage partition per (browser profile, computer).
- **Finding the port is never required.** Three ways, in order of how often they are used:
  a click on the URL the program printed; the port mark, read from the same printed text and
  confirmed by a connection test; and typing `localhost:PORT` in the address bar of a tab of
  that computer, which always works because the tab's computer decides the route. No
  process scan is used.
- **Things that are not a cmux browser tab** (a database client, another browser, a phone on
  the LAN, a webhook into a dev server) use an explicit forward: a person names the port, in
  either direction (a port on this Mac that reaches the host, or a port on the host that
  reaches this Mac). A forward is listed with its state, survives a reconnect, binds to
  loopback unless the person asks for more, and closes with its Space or by hand. The
  address then differs from the service's own name, so a service that checks its host name
  or certificate may refuse; the tab path has no such limit.
- Until the engine change ships, the existing in-app loopback proxy stays as the path. It is
  removed in the same release that ships the engine change.
- A tab on the system web engine cannot do this today; a loopback link from a remote
  terminal opens in the Chromium engine.

## 6. Rules for the hard cases

- **Which computer a thing is on is stored with the thing**, never derived from the Space at
  read time. Changing a Space's computer changes nothing that exists.
- **Offline is a state of a pane, a row and a Space**, each from the session state.
- **Install consent (D6)** is saved per host key. A changed host key asks again.
- **Host-requested browser opens (S10)** are a request from host to client that the client
  may refuse. It can never name a computer: the client uses the sender's. It opens at once
  only for a loopback URL, or for an http(s) URL from a terminal the person is attending;
  everything else waits for a click on the tab's mark.
- **Cloud machine life cycle (D5)** belongs to the workspace that created the machine. A pane
  from another workspace on that machine is a guest and never pauses or deletes it.

## 7. Order of work

| Step | Work | Proof |
| --- | --- | --- |
| 0 | Measure today's paths on real macOS, Linux and Windows hosts: reconnect time, survival of a 60 s cut, forward throughput | numbers per host operating system |
| 1 | Session layer over the SSH carrier, behind a capability; terminals and forwarded connections on native streams; resume | a terminal and a streaming download survive a carrier kill with no visible break, on all three host operating systems |
| 2 | Enrollment by SSH and by code; device keys; host key list | a second client is refused until enrolled; removal takes effect at once |
| 3 | Relay carrier (outbound 443) and Direct carrier; route list | the same session moves SSH to relay to direct with no visible break; works with UDP blocked and through a web proxy |
| 4 | Administrator policy | each locked feature is refused with its reason on each operating system |
| 5 | Browser engine routing; remove the in-app proxy | no listening port on the client during S3 |
| 6 | Remove the transports of 4.3's last paragraph, one at a time | their traffic already rides the session |
| U | Product slices, independent of the carrier: Space computer and folder, mixed workspaces, links and port mark, host-requested opens and Sign In, Cloud Space | scenarios of section 2 |

### 7.1 End-to-end proof: terminals, browsers and chats (D15)

Every release of this feature is proved end to end on the real app against real hosts, for
all three kinds of pane, on each host operating system and each carrier that exists:

| Pane | Proved |
| --- | --- |
| Terminal | create in a remote Space, type, run a program, split, start folder; carrier kill, client restart, host cmux restart and update: same program, full scrollback, keys typed in a short break arrive once |
| Browser | link click and port mark open the host's `localhost` page in a split; HTTP, WebSocket, server-sent events and a large download; no listener on the client; a decoy server on the client's same port is never reached; the page recovers after a carrier kill; two computers' `localhost:PORT` side by side stay separate |
| Chat | new chat in a remote Space runs its agent on the host in the Space folder; a turn with a tool call that edits a file on the host; streaming output; the turn keeps running with the client asleep and the transcript is complete on return; Sign In on the host through the forwarded callback; a link in the chat opens with the chat's computer |

The agent in the chat proof is a scripted stand-in on the host, so no credential is needed
and the run repeats exactly. A run with a real signed-in agent is a separate, person-run
check.

### 7.2 Rust state machines

Session, handshake, enrollment, carrier and stream life cycles are written so that an
illegal transition does not compile: each state is its own type and each transition consumes
the old state. Wire-driven state that the compiler cannot follow stays an enum.

## 8. Open points

1. The better rule for agent sign-in on a person's own hosts (D7 is "for now").
2. Auto-open the browser split when a dev server starts (today: the mark only).
3. A Cloud Space's idle rule for a machine with no attached client and no running agent.
4. A default relay: none for now (Lawrence, 2026-12-09), so reach is SSH and Direct until a
   person or a company configures a relay; a default relay comes later.
5. Whether mesh-identity enrollment (4.5) is on by default on a personal machine.
