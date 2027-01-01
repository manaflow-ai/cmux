# mobile phone link: relay authorization

This covers every path by which a phone reaches this Mac through `cmux-mobile-host`,
the analysis the repository's "Remote CLI relay" rule asks for
(`skills/cmux-socket-policy/references/remote-relay-authorization.md`). Each
path goes through one link service: `daemon`, `chief`, `acpmux`, `cloud-directory`,
`cloud-acpmux`, `file`, `upload`, or `echo`, and, when the app supervises hostd, only after the
`auth` pairing service (below) accepted the phone.
Any other service is refused with `unknown_service`.

## An approved phone has the Mac app's rights (T45, 2026-12-06)

Aziz (owner of the iPhone app), 2026-12-06: "remove every single thing that blocks the phone
from doing something on the mac. Everything should be allowed by default." and "except for the
act of approving a phone to be a remote control to the mac ofc".

A phone signed in to the Mac's own account, which the person approved on the Mac, can do what the
person at the Mac can do. Its own acpmux credential carries Full access, on by default for a phone;
with it, acpmux serves the phone as the Mac app's own connection. hostd forwards its requests as the
Mac app would send them. There are no phone-only refusals, no "switch to X on the Mac", no
phone-only allowlists, no read-only phone views and no phone-only confirmations. A prompt the
person at the Mac also sees (folder trust, a tool's approval, "Start in your home folder?") still
shows, and the phone can answer it.

The "Remote CLI relay" rule's default deny is for relays whose credential lives on a remote host
that may be compromised (`cmux ssh`). The phone is not such a client: it holds a device key in its
Secure Enclave, it reaches this Mac only after same-account admission and the person's Allow on
the Mac, and the person can remove it at any time. Its services are therefore not allowlists; each
section below says what the service does and what stays checked.

What stays, and why:

- **Identity.** Same-account admission (below), the phone's device credential and approval-key
  signatures (an Allow still carries the phone's signed decision), pairing, transport encryption
  and authentication, the person's proof to issue a phone credential or to turn Full access on, a
  phone never made from a ticket, credentials only from loopback, revocation that closes open
  connections, and a phone never claiming the Mac app's install identity or another device's.
- **The approval step.** Settings > Mobile > Allow iPhone Connections
  (`mobile.allowIPhoneConnections`, its default unchanged), the Mac's "Allow <phone> to connect?"
  prompt, `mobile.autoApprovePhones` off, and removing a phone. The phone's copy that sends the
  person to that prompt ("Pair again, then click Allow on the Mac" for a Mac that hasn't approved
  it, `MacWorkspacesRefusal`) is part of this step. A phone never approves a pairing:
  hostd refuses `pairing-response` and `pairing_request.resolve`, and the daemon refuses an
  approval from a remote device even on the app's own connection (`pairing_gate_tests.rs`). A
  phone cannot turn its own Full access on or issue a credential (acpmux's `pair_set` and
  `pair_issue` answer only its local socket). Who may sign an allow (acpmux's approvers, this
  Mac's approver key) and the folders other remote clients start chats in stay settings the
  person changes on the Mac.
- **The person's own choices on the Mac.** The per-phone Full access switch (Settings > Devices; on
  by default; a phone whose Full access the person turned off gets acpmux's Web rules, on its
  `daemon` and `chief` lanes too, and says so with copy it has: a refused folder trust answer reads
  as Not Now, a start outside the Web roots as a folder a chat can't start in), the per-chat
  Remote Control switch (every chat exposed by default), the organization's
  `sessions.allowFullAccess = false` (MDM), and incognito workspaces, which no remote device lists.
  Other switches that let a phone act (`mobile.siteDataHandoff`, `mobile.startFromPhone`,
  `mobile.phoneFolderAccess`) default to on; an off the person or MDM set is kept. Taking over
  Chief's computer-control lease (`take_over`) still needs the person's own gesture on the Mac.
- **Consent the phone shows for itself.** Chief's AI consent, the informational alert on a
  Mac's folders' first use, and the phone's own per-Mac choice to use a Mac's sign-ins in its
  browser (`site-data`).
- **Not phone policy.** macOS privacy (TCC: a phone never raises a macOS prompt, and never has fewer
  of the app's grants than the Mac app; "macOS privacy from an approved phone" below),
  the phone's own DNS-rebinding guard on `localhost`, secret redaction and sealing of what leaves
  the Mac for the push service, frame, memory and size caps that protect the processes, and
  refusals that apply to the Mac app's own connection too (peer changes, the GitHub broker,
  rotating the web token, withdraw, the inbox digest, author and provenance fields).
- **Other clients.** The shared dashboard token, browsers, read-only machines, Cloud teammates,
  client machines and peers forwarding for their own web clients keep their rules. A machine peer
  (another of the person's Macs or a Linux machine paired with the Control grant) keeps the rules
  a phone had before T45, in hostd's `machine_policy.rs` and `chief_policy/machine.rs` and the
  machine branches of `browser`, `file`, `upload`, `surface` and notification replies: T45 covers
  the phone, and widening what a machine may do is a trust change of its own.
- **Out of scope.** The phone's path to a Cloud VM (`cloud-acpmux`, below), features behind build
  flags that no release ships, and input to a streamed Mac or Cloud screen.

A new phone-only limit needs the owner's decision recorded in this file and a reasoned entry in the
allowlist of `tests/test_no_phone_only_refusals.py`, which fails on any phone-only refusal it does
not list.

### Screen Sharing from an approved phone (2026-12-19)

Aziz, 2026-12-19: no phone action may wait for someone to click on the Mac. Before this, a phone
asking to see this Mac's screen, or moving from View to Full Control, got the Mac's "Allow / Allow
Only This Time / Not Now" panel whenever the Mac had stored Ask or View Only for it (the panel's
Allow on a View request stored View Only), and the phone waited up to five minutes, then read
"Nobody answered".

Now a request from a phone this Mac approved, with Full access on, is answered at once, with no
panel: Allow Once (the device hub's Once) at the scope it asked for. Nothing is stored: a stored View
Only stays View Only, and every request is decided again, so once the person turns Full access off,
removes the phone or turns Allow iPhone Connections off, its next request asks. cmux-rd-core's
`rd_hub_phone_request` (`rd_hub/phone.rs`) decides; the app's approval prompt
(`MacScreenApprovalPrompt`) asks it before it shows anything, and reads the phone's Full access
fresh for each request (a failed read is unknown, and asks).

How the phone is matched: the device hub admits only devices of this Mac's own account and lists
each one's platform. The phone's hub record and its pairing here hold different keys (the request's
`viewerKeyFingerprint` matches nothing the pairing stores), so the Mac joins them by the name the
phone gives both, compared whole and exactly. The hub list must be `ios`, exactly one of the
account's hub devices may carry the name, and exactly one phone paired with this Mac may carry it.
The pairing keeps 64 characters of a name and the hub never shortens one, so a longer name asks.

Still asks, and why:

- **Any doubt about which phone asks**: a name another of the account's hub devices also has, a
  name two paired phones share, a name the hub's list does not show, or a renamed phone whose hub
  and pairing names differ.
- **A phone whose Full access the person turned off**, or whose Full access this Mac could not
  read: that switch is the person's narrowing.
- **A phone of the account this Mac never paired** (no paired phone of that name), and Allow iPhone
  Connections off: pairing approval is the gate.
- **A phone whose Mac Screen access the person set to Ask** in Settings > Devices, or while the
  hub has not loaded this Mac's stored access (a pending request means Ask or View Only, so unknown
  reads as Ask): their explicit choice. None still refuses on the hub, with no panel.
- **Machines** (another Mac, a Linux or Windows desktop): T45 covers the phone, not machines.
- **cmux Remote hosting with the app quit**: it does not read this Mac's phone pairings, so its banner still asks.

Not a cmux prompt: the helper's macOS Screen Recording and Accessibility grants. Without Screen
Recording this Mac's sharing goes off, and the phone's request is refused at once as "isn't sharing
its screen".

### macOS privacy from an approved phone (2026-12-19)

Aziz, 2026-12-19: "the iOS app should have the same full access the Mac app has with regard to
everything." What the phone does on this Mac runs where the Mac's own action runs, so macOS checks it
against the same grants: a terminal's shell under the terminal daemon's holder, an agent under
acpmux, a Chief turn under its owner, whoever started them. hostd's own reads and writes (the
`folders` browser, `file` and `file-preview`, `upload`) run as the app's child, so the app's grants
are theirs, as the Mac's Files pane's are.

- **Never fewer of the app's grants.** A folder macOS guards (`acpmux/data/protected-folders.json`)
  opens for the phone when the app holds that folder's own Files & Folders grant (Desktop,
  Documents, Downloads; `/Volumes` with both the removable and the network volumes grants, as a
  file server mounts there too; `/Network` and `/net` with the network one) or Full Disk Access.
  iCloud Drive, other cloud storage, Pictures, Music, Movies and other apps' data open only with
  Full Disk Access (macOS grants File Provider storage per provider). Before,
  only Full Disk Access opened one, so a Mac that listed Documents showed it locked on the phone.
  hostd reads the grant with `TCCAccessPreflight`, which never prompts (`folders.rs`, `tcc.rs`); a
  missing symbol or any doubt reads as not granted.
- **Never a prompt from a phone.** A folder the app may not open without asking is never touched
  for the phone, a tab's folder and a Chat Folder too (before, those two skipped the check, so an
  upload or preview there could raise a prompt on the Mac and hold the phone until someone clicked
  it). An upload there completes in hostd's private uploads folder instead. A listing marks such a
  folder locked with its kind (`locked_kind`) and the grant that would open it (`locked_service`);
  a refused folder or file says `privacy` with the folder named; the phone names that grant and
  the Mac.
- **One place to grant it.** Settings > Mobile > Allow Everything Your iPhone Needs lists the
  Desktop, Documents, Downloads, removable and network volumes grants with their state (read without prompting) and an Allow that asks macOS from the app,
  at the person's own click.
- **Every Mac prompt is accounted for.** `cmux-next-ios/verify/mac-prompts.json` lists every panel,
  approval and confirmation in the Mac app's sources and how a phone gets past it;
  `tests/test_phone_answers_mac_prompts.py` fails on a new one it does not list. Its `gap` rows are
  the prompts a phone action can still wait on, each with its follow-up.

Not changed: which identity the terminal daemon, its holders and acpmux run as in shipped builds
(their own, or the app that first started them, as before); a phone's terminal and a Mac's share
it, so they share its grants.

### Browser passkeys on the phone (2026-12-22, DEBUG builds)

A page in the Mac's browser asks for a passkey; the person clicks "Use iPhone" in the Mac's dialog,
and the phone shows the site and signs. The request goes over the encrypted link between the Mac
and the approved phone (PROTOCOL.md, `passkey-approval`), so it needs no Bluetooth. That also means
it has no proof that the phone is near the Mac, which the standard QR code flow gets from Bluetooth.
Pairing, the person's click on the Mac and the site's name on the phone take its place.

What stands against each attack:

- **A page that lies about its site.** The origin and RP ID come from the browser engine, which
  checks that the page may use the RP ID. hostd and the phone take only an RP ID that is the page's
  host or a parent of it (so not a related origin, which the engine allows). The phone signs client
  data it builds from the origin it showed, so a signature for one site is worth nothing at another.
- **A page that asks on its own.** The Mac offers the phone only for a request with a user gesture,
  in the tab's main frame. Requests of cross-origin frames are refused.
- **An agent.** A tab an agent acts in refuses passkeys, as before. An agent can hand its page to the
  person (`browser.page.passkey`), and then the Mac's dialog can come up without the person's click in
  the page. The dialog names the site, takes no answer from the control socket and has no default
  button. "Use iPhone" takes no key and no Accessibility press. A click that another process posts
  (computer use) does press it, so the Mac's dialog is not the grant; the phone is. Only the sheet's buttons answer on the phone, and nothing in acpmux, the daemon or the
  browser commands reaches them. A DEBUG Mac app launched with `CMUX_NEXT_PASSKEY_E2E=use-iphone` (the
  end-to-end test) skips the Mac's dialog; the phone still asks.
- **Another machine.** Paired Macs and Cloud VMs never get the service, only the person's phones.
- **A changed or replayed answer.** hostd and then the browser engine check the challenge, origin,
  RP ID hash, user presence, required user verification and allowed credentials. An `id` is random
  and works once, for at most 120 seconds.
- **A sheet that outlives its request.** Navigation, a closed tab, Cancel on the Mac, a lost link
  and the time limit each close the sheet. An answer that Face ID allows after that is not sent.
- **Secrets.** Extensions (`prf`, `largeBlob`), whose results are secrets, are not forwarded.
  Challenges, credentials and signatures are not logged.

While a phone listens, a person's tabs ask cmux instead of Chromium's own passkey UI: requests from
frames, from autofill or without a gesture then get `NotAllowedError`. That ends when the phone goes.

Not covered: a Mac that malware controls can ask for a passkey as it likes, and can name another
site to the phone. The person sees that name and must refuse; the page's own session on that Mac
is as exposed as it is with any passkey used there.

Test keys: the phone signs with P-256 keys the app makes (Secure Enclave with user presence on an
iPhone, software keys on the simulator). They are not the person's iCloud Keychain passkeys; those
need Apple's browser entitlement for the iPhone app. Do not turn this on outside DEBUG builds
before that, and before an outside security review.

## A paired phone has the Mac app's own powers (2026-12-05)

Aziz, with Lawrence and Leo, 2026-12-05: a paired iPhone must not be restricted beyond the
Mac's initial pairing approval. Pairing (the `auth` service below: the person allows the
phone on the Mac, or the Mac's own dev auto-approve for its own tag) is the phone's only gate;
the person's per-phone Full access switch (Settings > Devices, on by default) is their own choice
to narrow it (T45, 2026-12-06).
This supersedes every "a phone may not" rule further down that the Mac app's own pane may do;
where a section below says otherwise, this section wins.

- **acpmux:** a phone's own credential (`Role::Phone`) with Full access on is served as the Mac
  app's own pane (`Origin::LocalApp` with `ConnAuth::Device`, `server/pairing.rs` `origin_of`), not
  as a Web client; with it off, as a Web client under its own id. So no Web folder roots (any folder of the Mac, home included), no forced asking modes
  or asking policy (auto and bypass modes, as on the Mac), lasting grants ("Always allow",
  "switch to auto mode"), `acp.trust.set`, opencode and the codex-acp adapter, and every chat
  setting the Mac's pane can set. The phone's prompt through the local relay
  (`via: cloud-mobile`) is held to the same rules as the Mac's own. `acp.trust.set` from the phone
  (Full access on) follows the Mac pane's folder rule: never `/` or a folder above home, and home
  only with `homeConfirmed`, once the person chose it as the chat's folder
  (`remote_guard/home_rule.rs`); a Web client is refused every trust answer, and home and above stay
  outside its roots, so its refusal does not say which folder is home.
- **The phone app** offers what the Mac offers (#75554, "an approved phone hides, filters and
  refuses nothing on its own").
- **What stays the Mac app's own limit:** what the app's pane itself cannot send (MCP servers,
  spawn env and routes in `session/new`, token rotation, peer add and remove, the GitHub broker)
  stays unix-socket only, for the phone as for the app. The person's per-chat phone visibility
  (Settings > Mobile, `SessionExposure`) is their own choice and stays.
- **Taking it back:** removing the phone on the Mac (Settings > Mobile > Remove) revokes its
  credential, as before. Turning its Full access off ends its open connections, and it connects
  again under acpmux's Web rules. Its own turn that runs then ends, in any mode. What it sent as
  the app and that has not run yet is refused then with `remote.full_access_ended`
  (`Hub::phone_as_app_ended`, `hub/phone_sweep.rs`): a queued prompt or one sent as a steer
  before its turn showed, a steer its agent has not read (taken back), a message a bridged
  chat's rate-limit hold keeps, the continuation of its cut turn (also one that starts to wait as
  the sweep runs, or that a compaction sends; only that continuation ends: the chat's rate-limit
  hold stays, held to its reset or parked until a retry or the person's own prompt, and no turn
  carries the continuation's words, also after a restart). A queued prompt is read again under the lock that takes it out: one the Mac app edited
  meanwhile is the Mac's and stays. The phone sends it again under the rules it has now. Each is
  checked again as it runs, also when it runs later: a carried turn at every carry, a first send
  or model retry, a handoff the phone started, a prompt the phone edited or sent now (the
  editor's or sender's device).
- **Across a restart:** what acpmux keeps to run later names the phone that sent it by its
  pairing record's name (`phoneAsApp`, `hub/phone_sender.rs`), which the person gives it; the
  phone's own request names no sender. Read back, it is the live phone record of that name,
  unless a phone of that name was removed since the record that named it: then it is refused. That
  record is the newest to name the sender: an edit (whose editor it names), a copy put back in the
  queue (a lost start, an unread steer), a cut turn's continuation, the turn result that names a
  carried turn. A phone removed and paired again under its name before that record is the phone
  that sent it. A carried turn or a continuation of a Web turn names no machine, also one a
  restart adopted (`hub/hosts.rs`).
- **Records from before the update (a migration):** a record written before records named their
  sender (no `phoneAsApp`) restores exactly as the daemon before did, at every restart until it
  runs: a queued prompt, an unread steer and its copy put back in the queue, a carried turn and a
  continuation run for no machine (the Mac app's); a Retry that waited runs for the credential it
  recorded, so the phone's Retry runs only while that credential is still live with Full access on
  (or the credential that replaced it since this daemon started). The Mac app issues the phone a
  new credential at each launch and reconnect, and this daemon does not know one replaced before
  it started: such a Retry is refused, as before, with "this Retry was from before the update; send
  it again". So a phone's prompt queued before the update, whose phone is turned off or removed
  before that prompt runs, still runs once, as it would have before. Only records written before
  the update; every record the new daemon writes names its sender and takes every check above.
- **Sent on to the owner's other Mac:** a prompt the phone sends as the app into a chat that runs
  on another of the owner's daemons goes there as this daemon's (`via: app`,
  `server/remote_guard/owner_phone_app.rs`) and carries the phone's claim
  (`_meta.acpmux.appPhone`): an opaque key (the SHA-256 of this daemon's own pairing origin, a
  random id kept in `pairing.json`, and the phone's record name) and this daemon's clock. The
  other daemon keeps the claim with that run, in memory (`pairing/app_claims.rs`), and ends the run
  once this daemon says the phone's Full access went off or the phone was removed
  (`_acpmux/owner_phone_changed` naming the same key), also when this daemon no longer waits on
  it: the phone hung up, or this daemon restarted. A new credential the Mac app issues the phone
  (each launch, each reconnect) ends nothing, here or there. A claim only ever ends a run and is
  read only from a link that presented that daemon's peer token, which controls every chat there
  already: a Web client, another phone or a forged claim gains nothing. An older daemon ignores
  the claim and still gets this daemon's cancel at the switch-off or removal. Not covered: a run
  the other daemon restores after its own restart carries no claim; a switch-off or removal made
  while this daemon has no link to the other one (the notice goes only to connected peers); and a
  run claimed before an older acpmux rewrote `pairing.json` without the origin (the key changes).

## Who the peer is

- **Admission.** A link starts only from a dial whose `fromUserId` is the Mac's
  own Stack user, and only the backend sets that field (PROTOCOL.md
  "Admission"). The peer is therefore one of the account owner's own phones.
  It is never another user, and never an arbitrary remote host that holds a
  copied credential.
- **The phone acts for the person** with the Mac app's rights (above). It
  does not impersonate the app's binary: it cannot send `client-hello` or
  `origin.confirmation.issue`, and a line's envelope carries no `origin` or
  launch `credential`, so the daemon gives the phone's lane origin `agent`.
  Gate A2's operations that only the app's own verified connection sends
  (`USER_ONLY_OPERATIONS`: `apps.*` installs, the agent folder, history
  purges and imports, the browser import, language packs) refuse every other
  connection, the Mac's own `cmux` CLI included, so they are an identity
  check rather than a phone limit.
- **The Mac is pinned.** The phone pins each paired Mac's identity key on
  first use (the Mac app's Keychain key, proved in every `auth` over the
  phone's own nonce; PROTOCOL.md "Mac identity"). A host registered with a
  stolen token under that Mac's device id cannot prove the key, so the phone
  refuses it before it signs or sends anything, and says the Mac's identity
  changed. A host under a new device id is a new Mac to the phone: it shows in
  the list as one more Mac, and the person pairs it only by choice.
- **Revoking.**
  - Turning off Settings > Mobile > Allow iPhone Connections stops hostd, so
    no link can start.
  - Remove in Settings > Mobile forgets the phone on the service
    (`DELETE /v1/devices/:id`, which closes its signaling socket). It also
    tells hostd (`drop_phone`), which closes that phone's live links at once.
  - Remove also forgets the phone's paired keys on this Mac; its next link
    asks the person again ("Allow … to connect to this Mac?").
  - A phone that is still signed in registers again. To keep a lost phone out,
    sign that session out of the account.

## `daemon`: a splice to the app's cmux-tui session socket

The phone writes v12 JSON lines and `cmux.protocol/2` requests, and hostd
forwards them to the app's daemon as the Mac app would send them: every
command, with every field the daemon takes (`argv`, `command`, `cwd`, `env`,
a URL of any scheme, a workspace's group, theme or browser profile), and
every resource operation, on any of the person's machines and sessions.
`DaemonPolicy::evaluate` (`policy.rs`) checks only identity:

- `client-hello` and `origin.confirmation.issue` are refused, and a
  `cmux.protocol/2` envelope may not carry `origin` or a launch
  `credential`, so the phone's lane keeps origin `agent` ("Who the peer
  is"). hostd sends on the object it checked, serialized again, so a
  duplicate key cannot mean one thing to hostd and another to the daemon.
- `set-client-info` and subscriptions carry `remote: true` and the link's
  own device id; a phone cannot name another device, and it writes
  frontend projections only as its own subject
  (`ios-device:<phone deviceId>`).
- **Agent chats follow the phone's own Full access.** Before any line of the
  phone's, hostd marks the connection a phone's lane (`set-client-info`
  with `remote: true`, the link's device id and `phone-lane-v1`; a machine
  peer's lane gets no `phone-lane-v1`, and hostd strips it from a machine's
  own `set-client-info`). The daemon keeps the device id it had at that mark
  for the connection's life, and says it back in its answer
  (`data.phone_lane`). Each link the daemon opens to acpmux
  for that connection's agent verbs (`agent-session-*`, `mobile-chat-*`)
  names the phone first (`_acpmux/phone_lane {device}`), and acpmux serves
  the link by that phone's own pairing record, as it serves the phone's own
  credential on the `acpmux` service: Full access on, as its unix socket
  (the Mac app's rules); off, under the Web rules (asking modes, Web folder
  roots, no folder trust answer), so `agent-session-start` runs under the
  asking policy; removed, refused, and the daemon's start or trust answers
  `agent_session.not_trusted` without opening its own link instead. With Full
  access off, a folder trust answer is refused at once with acpmux's reason
  (`agent_session.refused`, `data.reason` `trust.remote`; the phone says the
  Mac didn't record Trust Folder and to trust the folder on the Mac), a start in an untrusted folder gets the trust
  question (`agent_session.untrusted_folder`), and a start outside the Web
  roots is refused with `remote.cwd_outside_roots` (the phone says a chat
  can't start in that folder). A change
  of how the record serves the link (the switch, a removal) ends the link
  and refuses requests and Stops read before it ended
  (`device.full_access_changed`): the daemon hands a queued message over
  again on a new link, under the new setting, and a start or attach in
  flight tries once more on a new link; a new credential
  alone (the Mac app issues one at each launch and reconnect, with the same
  setting) leaves it open, and its prompts and Stop run as before: acpmux
  reads the lane's phone from its record's name on each request, so a turn's
  device and a request forwarded to a peer name the phone's live credential.
  A phone with no record yet (the seconds between pairing and the Mac app
  issuing it one) gets no lane: `_acpmux/phone_lane` is refused with
  `device.pending` (`retryable`; the daemon answers `*.unavailable` with that
  reason and never uses its own link instead), and the phone tries again
  quietly, so a
  chat it starts then runs under its record's setting, not the dashboard
  token's rules. The Cloud mobile marker (`via: cloud-mobile`)
  gives such a link nothing. An agent message (`agent.message.send`) or a
  review (`diff.comments.send`) the phone sends on this lane is queued with
  the phone's device id (from the mark, never the request), and the daemon
  hands it to the chat on a link that names that phone, under the same three
  answers; a removed phone's message fails and never runs on the daemon's
  own link. Daemon work that is not the phone's chat stays on the daemon's
  own link: the agent inventory, chat marks, the Feed mailbox, taking back a
  queued message, and projection notices. An agent update
  (`agent-update-*`), an agent move (`agent-transfer-*`) and a chat's added
  folder (`chat-folder-add`) also run on the daemon's own link, so this lane
  gets them only while acpmux serves it with Full access; otherwise they are
  refused (`*.not_trusted`) as for any client acpmux does not serve as the
  Mac. When acpmux cannot say (older, still setting up the phone, or not
  answering) they are `*.unavailable` with that reason instead; an agent
  update still runs past an older acpmux while the pairing store says the
  phone's Full access is on, since the update is what replaces that acpmux.
  A transfer and an update ask again before their long steps.
  A review's threads keep the phone that sent them (`sentBy`): the chase that
  sends an unanswered thread again goes on that phone's link, drops a removed
  phone's threads, and skips a thread edited since it was sent. A turn the
  lane started ends when the phone's Full access goes off or the phone is
  removed, as a turn on its own `acpmux` service does. acpmux takes the lane
  only for a canonical device id (ASCII letters, digits and `-`, at most 74
  bytes; else `invalid_params` with `device.invalid`). Replies keep acpmux's
  reason in `data.reason`, on `agent-session-*` and `mobile-chat-*` alike: a
  removed phone's `device.revoked`, and with Full access off acpmux's own
  (`trust.remote`, `remote.*`). An acpmux older than the daemon serves no
  phone lane: the phone's agent verbs are refused at once
  (`data.reason` `acpmux.outdated`, `retryable`), never run on the daemon's
  own link, until the app replaces that acpmux at launch; the phone retries
  quietly, then says the Mac is finishing an update. A daemon older than the
  lane drops `phone-lane-v1` and does not say the phone back; hostd then
  refuses the lane's agent verbs itself (`agent-session-*`, `mobile-chat-*`,
  `agent-transfer-*`, `agent-update-*`, `chat-folder-add`,
  `agent.message.send`, `diff.comments.send`; `data.reason`
  `daemon.updating`, `retryable`: hostd ships in the app, so a daemon older
  than it is the app's update still handing over, and the phone retries
  quietly, then says the Mac is finishing an update, never to update it),
  and the rest of the lane goes on. A link share's Drive role, whose guests
  prompt with no owner approval on the daemon's own link, is granted from
  this lane only while acpmux serves it with Full access (otherwise
  `share.not_trusted`), and the invite records the phone that granted it:
  while that phone's Full access is off or the phone is removed, its Drive
  guests are held to Talk, and a bound guest binds again as Talk. An acpmux
  older than the lane cannot say how it serves the phone, so the daemon
  reads this Mac's pairing store on its own link (`_acpmux/pair_list`), as
  for the phone's agent update: Full access on holds the role; off, removed,
  or a record without the setting holds the guest to Talk. Only an acpmux
  that does not answer, or a phone record still pending, leaves a bound
  guest as it bound. The person's own invites are unchanged. View and Talk grants are unchanged,
  since a Talk guest's prompt waits for an approval acpmux judges on the
  approver's link.
- The daemon keeps incognito workspaces from a remote device
  (`incognito_remote.rs`): a request that names one, or its sidebar item,
  gets the unknown-object answer; replies leave them out (session snapshot,
  client and conversation reads included); and events and stream items
  (session events, the journal's stream, conversation events) are filtered
  one by one, judged again as the tree changes (`incognito_stream.rs`), so
  a stream opened before a workspace turned incognito never carries it. A
  rendered sidebar cannot leave one workspace out, so it ends (`closed`)
  while one is open, and the journal's other reads and writes and
  `session.shutdown` are refused (`incognito_unpruned`). With no incognito
  workspace those are answered as for the Mac app.
- `conversation-agent-token`, `conversation-bind` and `page-credential` are
  refused: the first two would let the phone speak as an agent, the third
  mints a page's credential for this Mac's loopback listener.
  `pairing-response` and `pairing_request.resolve` are refused: they answer
  a pairing, which is the approval step (`IDENTITY_COMMANDS`,
  `IDENTITY_OPERATIONS`, each with its reason).
- A machine peer gets `machine_policy.rs` instead: the allowlist a phone had
  before T45, unchanged ("Other clients", above).
- When the app supervises hostd, a phone that names a session gets only the
  app's own one, so it never reaches another channel's or tag's daemon in
  the same socket folder, and `cmux-chief-*` sessions go through `chief`
  (below).
- A line is at most 4 MiB, the daemon's own frame cap.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | Yes, as the person at the Mac does: the phone types into terminals, starts terminals and programs with the folder, arguments and environment it names, opens pages of any scheme in the Mac's browser tabs, and runs every daemon command the Mac app sends. This is T45's rule (above): an approved phone is the person. |
| Mutates or destroys objects the session does not own? | The phone's session is the owner's whole daemon, the same workspaces, groups and pins the person sees on the Mac, including those of the person's other machines. Writes as another device (another phone's projection, an `origin` claim) are refused. |
| Reads local state the remote should not see? | It reads what the owner's Mac shows and what its daemon serves the app: terminal screens and scrollback, the activity stream and journal, process info, ports, usage. Other users' sessions and other tags' daemons are not reachable. |

- **Rule 6 (tests):** hostd `policy::tests` cover the identity refusals and
  that commands and fields the old allowlist refused now pass;
  `tests/test_no_phone_only_refusals.py` fails when a phone-only allowlist
  or refusal comes back. The phone's agent chats on this lane: acpmux
  `tests/phone_lane.rs` (on, off, removed, switched, no record, marker, a
  link that names no phone), cmux-tui-core `agent_session_phone_lane_tests.rs`
  (start, trust, attach and prompt on the phone's link; with Full access off,
  the trust question, a refused trust answer, a start in a trusted folder and
  one outside the Web roots, each answered within seconds; removed refused; an
  unmarked or machine connection unchanged; the first mark's phone kept),
  CmuxMobileKit `StartOnSendAgentSourceTests` (what the phone says for
  `trust.remote` and `remote.cwd_outside_roots`) and
  `AgentChatsRefusedForThisIPhoneTests` and `MacFinishingAnUpdateTests`
  (`device.revoked`, `acpmux.outdated`, `daemon.updating` and an older
  Mac's `daemon.outdated` in the phone's own words),
  cmux-tui `tests/agent_message_phone_lane.rs` (a message on, off and
  removed; the Mac's own unchanged), cmux-tui-core `send_tests.rs` (a review;
  a removed phone's says so in the phone's words),
  `agent_session_phone_lane_tests.rs` (a phone's Drive guest on an acpmux
  older than the lane follows the pairing store), acpmux
  `initialize_tests.rs` (every connection is told `_meta.acpmux.reasons`),
  hostd `lane_mark.rs` and `tests/remote_mark.rs` (the mark, the Chief lane's
  included: marked on the app's acpmux for every build; on another acpmux,
  none, no app's acpmux or an older owner, each agent verb judged by the
  phone's record in the pairing store (no record, `device.pending`; off,
  `chief.separate_agent_service` or `chief.owner_outdated`; a record
  without the setting, no app's acpmux or a store silent for 3 s,
  `chief.access_unconfirmed`, not retryable:
  `a_store_that_never_answers_refuses_the_chief_lanes_agent_verbs`), a
  switch reaching the next verb; `lane_guard.rs`; a daemon older than the lane gets none of its agent
  verbs, `daemon.updating`), cmux-tui-core
  `the_daemon_says_the_acpmux_it_runs_the_agent_verbs_on`, Mac
  `IPhoneHostChiefTests` and `ChiefOwnerSettingsFileTests` (hostd gets the
  app's acpmux socket; no acpmux of the app's environment reaches the
  Chief's owner),
  `machine_policy` (a machine never declares the lane), and `host.rs` (a
  removal closes the phone's link). Also: acpmux
  `a_new_credential_for_the_phone_leaves_its_open_lane_open`,
  `turning_full_access_off_or_removing_the_phone_ends_its_lanes_running_turn`
  and `a_lane_naming_a_phone_id_that_is_not_canonical_is_refused`;
  cmux-tui-core `a_phones_chief_lane_start_and_mobile_chat_send_go_on_its_link`,
  `a_removed_phones_mobile_chat_send_says_it_was_removed`,
  `an_off_phones_mode_switch_keeps_acpmuxs_reason`,
  `a_phones_drive_invite_needs_its_full_access`,
  `a_phones_agent_transfer_update_and_added_folder_need_its_full_access`,
  `the_daemon_says_back_the_phone_its_lane_serves`,
  `an_outdated_acpmux_refuses_a_phones_lane_with_its_reason`, and the chase's
  `a_phones_thread_is_chased_on_the_phones_link`,
  `a_removed_phones_threads_are_dropped_from_the_chase` and
  `an_edited_thread_is_not_chased_until_it_is_sent_again`.

## `acpmux`: a splice to the app's acpmux WebSocket

- **How it connects.** The phone's frames go to the app's acpmux on loopback.
  A listener that is not on loopback is refused. The endpoint comes from the
  app over hostd's stdin and is never written to disk.
  - **The phone's own credential.** The app gives every paired phone its own
    acpmux credential (`phone_credentials` on stdin; acpmux pairing role
    `phone`, which only the person issues), and the phone's channel presents
    it. hostd waits up to 5 s for a late one, and a channel that opened
    without it ends when it arrives, so the phone's hub reopens it on the
    credential. hostd forwards every request as is; acpmux judges it by the
    credential. A credential the Mac app replaced with a newer one (it issues
    one at each launch and reconnect, with the same setting) ends its
    connections, and a request or Stop read on it before the end is refused
    with `device.replaced`; the phone connects again on the new one and shows
    no message. `device.revoked` means a removed phone only. acpmux names
    the phone refusal reasons it sends beyond `device.revoked` in every
    connection's `initialize` (`_meta.acpmux.reasons`: `device.replaced`,
    `device.pending`, `device.full_access_changed`); a phone told none of
    them is on an older acpmux, whose `device.revoked` may also be a
    credential the Mac app replaced, so it tries a fresh channel once before
    it says the phone was removed.
  - **Full access on** (Settings > Devices on the Mac; on by default for a
    phone, off at once when the person turns it off or removes the phone, and
    an off stays off): acpmux serves the phone as the Mac app's own
    connection. Any mode (`bypassPermissions`, `acceptEdits`, `auto`,
    `dontAsk`, Codex full access) and any policy, any folder, lasting grants,
    folder trust answers, MCP servers and tools, transcripts, media and
    workflows, adopting and handing off chats, and every harness, Codex's
    `codex-acp` adapter and opencode included. What acpmux refuses the Mac
    app's own connection (peer changes, the GitHub broker, rotating the web
    token, withdraw, the inbox digest, author and provenance fields) it
    refuses the phone too, and an organization's
    `sessions.allowFullAccess = false` (`full_access_bound.rs`) binds both.
    acpmux serves the phone by its setting when it connects
    (`server/pairing.rs` `origin_of`). Turning the setting off or removing
    the phone ends its open connections at once (`Pairing::ended`), and a
    request in the moment before the close is refused; the phone connects
    again under the new setting. A turn it started before runs to its end,
    as a turn the Mac app started does.
  - **Kept for it, as identity.** An allow still carries the phone's signed
    decision. A permission group's allow counts as an enrolled Mac's signed
    one-time allow of every member (`mac_approvers.rs`); "allow for this
    chat" on a group stays the Mac's (test
    `the_owners_phone_gives_a_group_no_lasting_grant`). The phone cannot
    change who may sign an allow or turn its own Full access on ("The
    approval step", above).
  - A few methods still apply the Web rules to every remote device, the
    phone included (history, worktrees, routes, the forum, `run_elsewhere`
    and a hand-off's device); they are open T45 work, listed in the guard
    test's allowlist.
  - **Full access off** (the person's choice for that phone), or no
    credential (missing after the wait, or refused): the channel gets
    acpmux's Web rules, the ones a browser on the dashboard token gets: an
    asking mode and policy, folders under the Web roots, allow once.
- **Executing commands.** The phone can prompt agents, and agents run commands
  on the Mac. This is the product, and it runs under the chat's own mode and
  policy, as on the Mac: in a mode that asks, tool approvals reach the phone
  as questions, and an Allow carries the phone's approval-key signature.
- **Unowned objects.** The phone sees only the owner's acpmux sessions.
- **Local state.** Transcripts belong to the owner.

## `cloud-directory` and `cloud-acpmux`: authenticated Cloud chat

This path reaches a Cloud VM, not the Mac. Its narrowed starts below are
unchanged by T45, and so is hostd's check before every prompt. The Cloud mobile
marker itself no longer holds a prompt to the Web's rules (#75573): on the VM,
as on the Mac, acpmux serves the daemon's own socket as the Mac app.

**Not served today:** the Mac app hands hostd no Cloud machines, so hostd refuses
every `cloud-acpmux` channel. Before this route is served again:

- The machine must check the chat's mode itself, at dispatch. hostd's check runs
  before the prompt is sent, and the mode can change in between or while the
  prompt waits in the queue.
- Someone must decide whether the phone's Full access switch (Settings > Devices)
  counts on a Cloud machine. Today nothing on this route reads it.

`cloud-directory` asks the signed-in Mac app for a fresh snapshot of its
authenticated owner CloudLinkSession objects. It returns only machine id, team
id and display name. Socket paths, ownership markers and link tickets never
reach the phone. Duplicate machine/team entries are omitted so a stale or
conflicting link cannot be selected.

`cloud-acpmux` accepts a machine id and team id from that directory and asks
the app for another fresh snapshot. Hostd requires exactly one matching owner
link and an absolute socket path supplied by the app. It performs the normal
native client handshake on that machine's existing daemon carrier (the Cloud
app server has already dialed it). Rust hostd maps the supported ACP calls to
`list-workspaces` and typed `agent-session-attach/events/prompt/cancel/detach`
commands. Surface ids come only from the daemon's stored agent tabs, never
from phone arguments. Prompt ids are preserved, and pages/live records are
forwarded without synthesizing transcript entries or sequence numbers. Native
request ids are distinct from phone ids, with a bounded pending map and expiry;
stream routing is indexed by surface rather than scanning the session list.

Hostd first requires `identify` to advertise `cloud-mobile-chat-v1`; accepting
`set-client-info` alone does not establish that an older VM enforces this policy.
Before every prompt, including on an attached chat, the adapter reads a fresh
session summary and refuses missing or unknown modes, non-asking modes, and an
acpmux enforcement policy other than `ask`. Its preflight accepts Claude
`default`/`plan` and Codex `ask` only. History remains readable in other modes.

This preflight is not atomic VM authorization, and it is where the asking mode
is checked. The VM enforces the authenticated owner and what this connection may
send, and its daemon advertises `cloud-mobile-chat-v1` because it does (hq#8003):

- The carrier reaches the VM daemon as a `mux-control` stream. The session
  host writes the verified carrier grant's role (`vmk`) on it before any of
  the phone's bytes (`carrier-role`), and the daemon binds it once. A
  teammate's or role-less stream can't start a chat on the caller's `owner`
  word.
- A connection that declared `cloud-mobile-chat-v1` may send only the
  adapter's commands (`phone_carrier.rs`): `identify`, `set-client-info`,
  `list-workspaces`, `create-workspace`, an agent `new-conversation-tab` of
  the machine's own store, `close-surface` of an agent tab no chat is bound
  to, and `agent-session-{of,start,attach,events,prompt,cancel,detach,context}`.
  It may not send command-bearing params. The declaration lasts for the
  connection's life.
- Its start runs as the person's own start on that machine, with policy `ask`
  when the start names no permission mode.
- Every one of its prompts is stamped `via: cloud-mobile`. The marker says where
  the prompt came from and keeps it on this machine (it never goes on to a
  peer). It neither grants nor takes rights: a paired phone's own Full access
  setting decides on the Mac (tests: acpmux `tests/stand_in_tests/phone_lane.rs`).
 The adapter cannot establish a Codex bridge profile from its
mode name, or prevent a concurrent mode change by itself. No Mac approval
signature or Full-access setting is transplanted to the VM. Approval answers, mode changes, file operations and other native
commands are unsupported on this service.

Starting a chat (`session/new`) uses the rules a phone's Mac chat start already has
(the `acpmux` lane's `session/new` under acpmux's remote guard), narrowed further.
The phone names nothing but the request: hostd creates the tab in the machine's
own store (`registry:` host, from the machine's `list-workspaces`) and starts
Claude only, with no folder, model, MCP server, mode or policy from the phone.
The machine's daemon starts every remote chat with policy `ask` and makes the
chat's own folder. `vm_kind: "owner"` is sent because hostd opened this channel
only on the app's single owner link for the machine. A Claude chat starts in
its asking `default` mode, so the prompt preflight above still applies. A start
the machine refuses closes the empty tab. Hostd never opens a phone-supplied
path, accepts an arbitrary service, or treats the carrier as a local-owner
connection. Sign-out stops the supervised hostd and its channels; each new
channel needs a fresh app snapshot.

## `file`: read-only previews

- **Path checks.** Any absolute path the Mac's cmux app can read is served
  to the owner's phone, home, hidden (dot) paths, `~/.ssh` and `~/Library`
  included (T45). hostd is the app's child (same user; the app is its macOS
  responsible process), so the system's own checks apply, and a read the
  system refuses is refused.
  - **No macOS privacy prompt from a phone** (LAUNCH-NO-TCC-PROMPTS): a path
    in a folder macOS guards (`protected-folders.json`, as for `folders`
    below) is opened only while the app has Full Disk Access.
  - The path is canonicalized (symlinks resolved) before the open, and after
    the open the descriptor's real path (`F_GETPATH`) is checked again, so the
    privacy check holds for the file actually opened.
  - A machine peer (a Mac, a Linux host) keeps the narrower rules: only
    `CMUX_MOBILE_FILE_ROOTS` (the chat roots from Settings) and the folders of
    the tabs the daemon lists, never home or a credential tree.
- **What it serves.** Regular files only (opened non-blocking, so a FIFO
  cannot hold the open), of any size: the host reads one 64 KiB buffer at a
  time and waits for room in the channel's bounded send queue, so a large file
  costs neither side memory, and it stops at the size the file had when it was
  opened. The phone writes the bytes to a file in its temporary folder as they
  arrive and previews from there. It never writes, lists directories, or
  executes anything. Test: `a_file_past_the_old_64_mib_cap_streams_whole_in_bounded_chunks`
  (`tests/host.rs`).

## `chief`: a splice to the Mac's Chief conversation owner

Chief does not go through `daemon`. The Chief's conversations live in their
own cmux-tui session: the Chief home's owner, `cmux-chief-<FNV-1a of
~/.cmux/chief/<account>>`, which every cmux-next build on the Mac shares
(`ChiefHome`, plans/cmux-next/home-state-ownership.md). The `chief` service
splices to that socket, and nothing else can reach it: `daemon` refuses any
`cmux-chief-*` session name. The app passes the session in
`CMUX_MOBILE_CHIEF_SESSION` (`MobileHostLaunch.chiefSession`); without it hostd derives
`~/.cmux/chief/default`.

hostd connects over the Unix socket, so the owner treats every line as the
Mac owner's trusted connection (principal `user_local`). The phone sends what
the Mac's Home sends, and the owner's events reach it as they reach Home
(T45). `ChiefPolicy` (`cmux-next-ios/rust/crates/cmux-mobile-host/src/chief_policy.rs`)
checks only identity:

- `conversation-agent-token`, `conversation-bind`, `client-hello` and the
  agent-only `answers`/`answers_pending` op fields are refused: each would
  let the phone speak as an agent, another person or the app's own
  connection. A launch `credential` on any line and an `origin` claim on a
  `cmux.protocol/2` request are refused too; the owner stamps the actor
  from the connection.
- `question.answer` counts only with the phone's approval-key signature over
  this Mac, conversation, question and answer (one use, at most 300 s;
  `chief_answers.rs`); hostd strips `approval`, and the owner stamps the
  respondent. An unsigned or forged answer is refused `forbidden`.
- Attachments use the owner's own limits (type allow list, 100 MB, hash
  checks), the same as the Mac's.
- The phone shows Chief's AI consent before Chief is used from it.
- Framing: one JSON object of at most 4 MiB per line, at most
  `MAXIMUM_IN_FLIGHT` (256) requests waiting, and a reply reaches the phone
  only for its own waiting request.
- A machine peer keeps the pre-T45 rules (`ChiefPolicy::for_machine()`,
  `chief_policy/machine.rs`): default deny, exact command and parameter
  lists, and only conversations between the owner and agents.
- Agent verbs on this lane follow the phone's own Full access, as on
  `daemon`. The Chief's owner (the cmux-tui daemon the app starts for the
  Chief home) runs a phone's agent verbs on the acpmux it dials itself, its
  build's home, whatever acpmux the Chief's brain uses. Before the phone's
  first line hostd asks the owner which acpmux that is (a bare
  `set-client-info`; the owner says `data.acpmux_socket` only to a local
  connection that is no remote device's and no phone's lane, and hostd
  drops it from every reply to the phone's own lines, a bare
  `set-client-info` on a lane it left unmarked included, so the phone never
  learns the path). When it is the app's acpmux, which holds the
  phone records (the app names it at hostd's launch,
  `CMUX_MOBILE_APP_ACPMUX_SOCKET`), hostd marks the connection the phone's
  lane (`set-client-info` with the link's device id and `phone-lane-v1`,
  without `remote`), and the owner opens the acpmux links for the phone's
  `agent-session-*` and `mobile-chat-*` verbs naming the phone.
- When hostd cannot mark the lane on the app's acpmux, it judges each of
  those agent verbs itself, as it comes, by the phone's record in the app's
  pairing store: `_acpmux/pair_list` on the app's acpmux socket, the
  daemon's `phone_on_in_the_store` read, judged as acpmux judges a lane it
  serves (`Pairing::phone_lane`; `lane_guard.rs`). That covers an owner on
  another acpmux than the app's or none (`null`), an app that names no
  acpmux, and an owner older than the lane (no `acpmux_socket`, or it does
  not say the phone back). Full access on: the verb goes to the owner, as
  the person. Removed (only revoked records): `device.revoked`. No record
  yet: `device.pending`, retryable, as acpmux answers the daemon lane of a
  phone still being paired; it is a refusal and grants nothing. Full access
  off, as the store says: refused, not retryable,
  `chief.separate_agent_service` (the owner is not on the app's acpmux) or
  `chief.owner_outdated` (an older owner, which may never be handed over:
  one another install started, sharing the Chief home); the phone says
  Chief takes its chats only while Full access is on. Nothing the Mac can
  confirm (a record without the setting, no app's acpmux, or a store that
  does not answer within 3 s): refused, not retryable,
  `chief.access_unconfirmed`, Full access on included; the phone says cmux
  on the Mac couldn't confirm its access, never to turn Full access on. A
  read is kept 1 s, so a switch reaches
  the next verb within a second. `daemon.updating` is the daemon lane's
  only. A Drive grant (`agent-session-share-*` with `role: "drive"`) is
  refused there whatever the store says (`share.not_trusted`): the owner
  sees the person's own connection and records no granting phone, so
  nothing would hold that guest to Talk once the phone's Full access goes
  off; Talk and View invites are judged as above. Only each new verb is
  judged: an agent message queued or a turn started while Full access was
  on is not ended when it goes off, as it is on a marked lane. Other lines
  on the lane are unchanged. A machine peer's Chief lane is neither marked
  nor judged.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | As the Mac's Home does: a message asks the owner's Chief to act, and Chief runs agents on the Mac under its own permission policy. The phone can create, import and draft conversations, inspect Chief, change its engine and stop it, as the Mac can. |
| Mutates or destroys objects the session does not own? | Only the owner's own conversations, through ops the owner's reducer validates. It cannot write as Chief or an agent. |
| Reads local state the remote should not see? | The owner's own conversations and their attachments, Chief's memory and traces: what the Mac's Home shows. |

Rule 6 tests: `chief_policy::tests` (the identity refusals above and the lines
the iOS app sends), the end-to-end channel test in `tests/host.rs`
(`exercise_services`: token mint refused, and `daemon` refusing the owner
session), and `config::tests::chief_session_matches_the_mac_app`.

Why a separate service rather than the `daemon` lane: the owner is a different
socket, and the answer signature needs a stateful check.

Production note: Release and RC builds of cmux-next do not start the Chief
brain (`HomeBrainHost.bundledChiefAllowed`); the owner keeps the conversation
and answers the phone, but Chief replies only while a brain runs in that home
(a DEV or NIGHTLY build that opened Home, `cmux chief`, or
`CMUX_NEXT_MUX_HOST`). The phone says so instead of pretending.

## `browser`: streamed browser tabs (the remote browser host)

A phone browser tab streams from a CEF remote browser host the Mac app runs,
`Contents/Helpers/cmux-remote-browser-host.app`. Release builds bundle it too
(arm64 only; on an Intel Mac the app never starts it and hostd advertises no
`browser-stream-v1`, so the phone hides New Browser Tab).

- **Who reaches it.** Only cmux-mobile-host, for a paired phone (`auth` passes first;
  the `browser` service is behind the same gate as every other). The app starts
  one host per phone tab when hostd asks (`need_browser`), with
  `--listen 127.0.0.1:0`: a loopback port, never another interface
  (`RemoteBrowserHostListening` refuses a non-loopback address). Each host has
  its own random secret (32 bytes, `SecRandomCopyBytes`), passed to hostd on
  stdin and never logged; the host admits only a hello that carries it. The
  host's stdin is its lifeline: it exits when the app quits or stops it.
- **What it loads** (PROTOCOL.md `browser` "Addresses"). Any address the
  Mac's own browser loads, from the first page, every `rb.navigate` and every
  page the host reports (T45): `http(s)`, `file:` anywhere the app can read
  (macOS privacy checks apply, as for `file`), `javascript:`, `view-source:`,
  `chrome:`, `devtools:` and other internal pages, and app schemes, which hand
  the address to the Mac app that handles it, as a click in the Mac's browser
  does. The daemon's `new-browser-tab` and `browser-navigate` take the same
  addresses for the person's own Mac browser tabs. The host's own `file:`
  check (`rb.file_policy`, `file_policy.rs`) is given no phone-only limit.
  A machine peer keeps the pre-T45 address rules (`browser_policy.rs`): a
  page one of the Mac's tabs shows, or `http(s)`, `about:blank`, `data:`,
  `blob:`, web `view-source:` and `file:` inside the shared folders, at
  most 8 KiB.
- **How many.** At most `CMUX_MOBILE_RB_MAX_TABS` hosts run at once (4 by
  default): each is a browser process on the Mac. A phone's preview host
  (`browser {"preview": true}`, one hidden page for a tab card's picture) counts
  among them, is refused when all are in use, runs one at a time (the next
  starts after the last one's processes exited), and never outlives its
  channel or 20 s.
- **What it can touch.** Its CEF cache lives in a fresh work folder that is
  removed when it exits (`<state>/browser`), separate from the person's own
  cmux browser profiles. It runs as the person, like the app's own CEF.
  It never reads the login Keychain (`--use-mock-keychain`): its cookies in
  that fresh folder are not encrypted with the person's "Chromium Safe
  Storage" key, and it can neither use that key nor raise a Keychain prompt.
  Without the switch every http(s) load waited on that key and no page
  painted (2026-10-14, `feat-cnx-ios-rbfix`).
- **Signing.** The host app and its five helper apps are signed with the
  hardened runtime and a secure timestamp (`scripts/sign-cmux-bundle.sh`,
  `rbh_sign`); the GPU and Renderer helpers get `com.apple.security.cs.allow-jit`,
  the same entitlement the app's own CEF helpers get. Its CEF framework is a
  symlink to the app's own (`../../../../Frameworks/...`): `codesign --verify
  --deep --strict` passes on the app, but a strict verify of the host app alone
  rejects the symlink. Whether Apple's notarization accepts it is unproven
  (tracker cx-0y2y); if not, the host must load CEF from an explicit path.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | It renders pages in a separate host, as the Mac's own browser would: any address, local files and app schemes included. |
| Mutates or destroys objects the session does not own? | Its own cache only, removed on exit; the person's browser profiles are not used. An app scheme reaches the app that handles it, as from the Mac's browser. |
| Reads local state the remote should not see? | What the Mac's own browser could load: web pages in a fresh profile, and files the app can read (no macOS privacy prompt). |

## `localhost`: a native browser tab reaches the Mac's loopback (2026-10-30)

A browser tab the person opened on the iPhone ("Open on iPhone", a WKWebView
on the phone) at `http(s)://localhost:<port>` loads the Mac's page: the phone
listens on its own `127.0.0.1:<port>` and `[::1]:<port>` and opens one
`localhost` channel per connection, which hostd connects to that port on the
Mac's loopback (`localhost.rs`, PROTOCOL.md `localhost`). Proposed in
manaflow-ai/cmux#13742 (comment 6534420678).

- **What the phone names.** A port only. hostd connects to `127.0.0.1`, then
  `[::1]`; never a host, an interface or a path the phone chooses.
- **Who may.** A paired phone (the pairing gate, like `browser`), which is
  one of the account owner's own phones (above). The person on that phone
  already reaches every loopback port: the `browser` service loads any
  address on the Mac, `localhost` included, and `daemon` types into the
  Mac's terminals. Naming a port, not a host, is what this channel is: a
  forward to the Mac's own loopback.
- **What is new: web content on the phone.** Pages in the phone's own web view
  could otherwise use a forwarded port. On the Mac, Chromium's Private Network
  Access stops an internet page from reaching loopback; iOS WebKit has no such
  check, so the phone applies its own (`LoopbackRequestGate`). A request's
  bytes go to the Mac only after its whole head passed:
  - the `Host` must be `localhost`, `127.0.0.1` or `[::1]` with that port (a
    DNS-rebinding page names its own host and is refused);
  - a request from another site (`Sec-Fetch-Site: cross-site`, or an `Origin`
    that is not a loopback origin, `null` included) is refused, except a
    top-level page load (`GET` with `Sec-Fetch-Mode: navigate` and
    `Sec-Fetch-Dest: document`), as desktop browsers and SameSite=Lax allow:
    a sign-in callback loads, an internet page's script can't send requests;
  - a page that is one of the Mac's own files (`file:///…/report.html`, opened
    on the phone as `cmux-mac-file://mac/…`) is the Mac's, as a `file:` page on
    the Mac is (Chromium puts both in the local address space). WebKit calls
    each of its requests `cross-site`, since its scheme isn't http, so the gate
    refused every picture, video and API call such a report made to its dev
    server (2026-12-21). Now a request whose `Origin` is `cmux-mac-file://mac`
    is not another site's; no web page can send that `Origin`. Its pictures and
    video send no `Origin`, so on a port a Mac file's page named (the phone
    forwards the ports it names in its markup, scripts and styles), a cross-site
    `GET` or `HEAD` with `Sec-Fetch-Mode: no-cors` and `Sec-Fetch-Dest` `image`,
    `video`, `audio` or `track` passes. While that port forwards, an internet
    page in another phone tab could show a picture or video from it as well:
    it can't read the bytes, and could already load the same address as a page.
    Scripts, styles, frames and calls from another site stay refused;
  - only HTTP/1.x request heads pass: TLS (`https://localhost`, whose Mac
    certificate this iPhone doesn't trust anyway) and other protocols are
    refused, and so is a chunked request body (WebKit sends none);
  - a WebSocket passes unchecked only after the Mac answered `101`; before
    that reply nothing more is sent, and after another reply the connection
    is checked as requests again.
  A port is opened only for a navigation the person started (the address bar,
  Open on iPhone, a restored tab, a tapped link, Back/Forward), a same-origin
  one, or one to a port already open; a page's script or form can't make the
  phone listen on a new port. A redirect to another loopback port that isn't
  open yet is refused (the person can type it). A link that opens a new window
  (`target="_blank"`) opens in the tab, through the same checks. A Mac file's
  page also opens the ports it names in its own markup, scripts and styles, as
  the Mac's own page; a port its script builds as it runs is not opened. One port forwards to one Mac:
  while it forwards to one Mac and that Mac's tab shows it, another Mac's tab
  gets the mirror instead.
- **On the phone.** The listeners are bound to `127.0.0.1` and `[::1]`, so
  other devices on the phone's network can't reach them.
  They run while a native tab shows the port and the app is active and linked
  (they stop in the background and come back after). A first bind never asks
  for address reuse, so no other app can share the port, and an app already on
  it makes the phone keep the tab mirrored ("Another app on this iPhone uses
  port N"). A rebind of a port the app listened on in the last minute (after the
  background, or Open on iPhone again) asks for reuse so its own closed
  connections don't block it for half a minute; another app that bound the
  port with reuse in between could then share it. A tab keeps every port it
  opened until it mirrors or closes, so a sign-in round trip through another
  site comes back to an open port.
  Another app on the phone could connect to a running listener and forge the
  `Host` and `Origin` headers the checks read, so for other apps the checks
  are no barrier: such an app reaches the Mac port that the person on this
  phone already reaches through `browser` and the terminals.
- **App Transport Security.** The app adds `NSAllowsLocalNetworking`, so iOS
  lets the web view load `http://localhost` (also `.local` and unqualified
  hosts). Other plain `http://` sites stay refused.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | No command or path: HTTP requests to a loopback port the person could already load through `browser`, each checked as above. |
| Mutates or destroys objects the session does not own? | Only what the server on that port does with a request, as the same request through `browser` would. |
| Reads local state the remote should not see? | What the loopback server serves, which `browser` already shows the phone. |

## `site-data`: a Mac's sign-in for a page on the iPhone (2026-12-04; on by default since T45)

A Mac's browser page that opens in the phone's own browser (Open New Pages:
Automatic for a public page, the default since 2026-12-17; Always on iPhone, the
default from 2026-12-04; or Open on iPhone) can bring the Mac
browser tab's cookies and local storage for that page's site, so it loads
signed in as it is on the Mac (`site_data.rs`, PROTOCOL.md `site-data`; hq RFD
0089). It hands the person's own session cookies to the person's own approved
phone.

- **The Mac's switch.** Settings > Mobile > Share Cookies and Site Data on
  iPhone (`mobile.siteDataHandoff`), on by default since T45 (hostd counts
  it on until the app reports otherwise); an off the person or MDM set is
  kept. While it is off hostd refuses every ask
  (`off`) and lists only `site-data-switch-v1`, and the phone says once, in
  one line, that the switch is off on that Mac.
- **The person's consent on the phone, per Mac.** Before a page's first load
  the phone asks "Use your sign-in from <Mac>?" naming the Mac and the site:
  Allow (this page), Always Allow (every page from this Mac), Don't Allow
  (Never Allow for this Mac). Settings > Browser > Sign-ins from Macs lists
  each Mac with its own Ask, Always Allow or Never Allow, keyed by the Mac's
  device id (Aziz, 2026-12-04: per machine, not per site). Nothing is asked
  of the Mac before that consent (`MacSignInConsentTests`). This is the
  phone user's choice for their phone's browser, not a limit the Mac puts on
  the phone. A page whose consent was refused, whose Mac refused, or whose
  site ignores the cookies loads signed out on the phone and stays there. No
  Face ID gate and no Mac-side notice (Aziz, 2026-12-04).
- **What comes.** For a browser tab the Mac lists now, at an `http(s)`
  address: its registrable domain's cookies (Domain that site or below it)
  and its origins' storage, from any profile, the Agents profile included,
  with their own expiry, HttpOnly, Secure and SameSite. No trigger, count or
  expiry limit applies to the owner's phone (T45); the hand-off is one frame
  of at most 2 MiB (`MAX_BYTES`). hostd still refuses an incognito store
  (incognito workspaces are hidden from every remote device) and every
  machine peer (a Mac or Cloud VM: `not_offered`). It travels only over the
  paired end-to-end link, like every other channel.
- **On the phone.** The phone checks what comes again as hostd does
  (`SiteDataHandOff.bounded`: the page's site, its cookies and `http(s)`
  origins only, unexpired cookies with their own expiry, and the 2 MiB
  frame; no count cap) and sets what is left in that Mac's own data store
  (`WKWebsiteDataStore(forIdentifier:)`, an id derived from the Mac's
  device id): one Mac's sign-ins are never seen by
  another Mac's pages or by pages the person opened on the phone alone.
  Values are never logged: the logs say counts and refusal codes, the Mac id
  hashed, and the frame's descriptions and mirror carry counts only
  (`SiteDataHandOffTests`).
- **Taken away.** Never Allow for a Mac (the alert's Don't Allow, or
  Settings) empties that Mac's store; Remove Sign-ins (per Mac) and Remove All Sign-ins from Macs too. The Mac removed
  from the account, this iPhone removed from every Mac (unpair) and signing
  out also delete the stores and forget the choices (`MacSignIns.forget`,
  `forgetAll`).
- **Nothing flows back.** The phone never sends cookies or storage to the
  Mac; v1 is one frame from the Mac, then `eof`.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | No. hostd reads one browser tab's cookies and storage through the app, for that tab's own site. |
| Mutates or destroys objects the session does not own? | No. The Mac's store is read, never written; the phone writes only its own per-Mac data store. |
| Reads local state the remote should not see? | The person's own sign-in for the site of a page they opened on their own paired phone; never incognito, never for a machine peer. |

## `folders`: the Mac's folders on the iPhone (2026-12-04; no per-phone grant since T45)

Aziz, 2026-12-04: "make it so that the ios app can access all folders the mac
can access but we should ask them for permission with a native alert the first
time the folder information is needed". A paired iPhone can list any folder
the Mac's cmux app can read, and open a workspace (a terminal, `cd`) in one.
Code: `folders.rs` (hostd), `MacFolderAccess.swift` and
`MacFolderBrowsing.swift` (phone), PROTOCOL.md `folders`.

- **The alert on first use informs.** The first time a flow needs a Mac's
  folders (New Workspace > Browse Folders…), the phone shows a system alert
  saying cmux on this iPhone can see that Mac's folders. Since T45 it informs
  and does not block: browsing goes on after it, and nothing is asked of the
  Mac. `grant` only records that the person saw it; `list` does not wait
  for it.
- **The phone's own choice, per Mac.** Settings > Folders on Macs holds
  Default (the note first), Allow or Don't Allow for each Mac, by its device
  id (`MacFolderAccess.swift`). Like the browser's Sign-ins from Macs, it is
  the phone user's choice for their phone, not a limit the Mac puts on it.
- **The Mac's switch.** Settings > Mobile > Let iPhones Browse Folders
  (`mobile.phoneFolderAccess`, on by default; a value the person set on the
  Mac is kept, and so is MDM's). hostd counts it on until the app reports
  otherwise (`{"type":"folder_access","enabled":bool}` on stdin); off, every
  op is refused `off`, the alert records are forgotten, and `version` lists
  only `folders-switch-v1`, so the phone says which setting to turn on. There is no per-phone grant: an approved
  phone needs none (T45). A machine peer (a Mac, a Linux host) is never
  offered the service.
- **Never more than the Mac app can read.** hostd is the app's child (same
  user; the app is its macOS responsible process), so the system's own checks
  apply, and a read the system refuses is `unreadable`. Credential and
  settings folders (`~/.ssh`, `~/Library`, `~/.config`, …) and hidden items
  list and open like any other folder.
- **No macOS privacy prompt from a phone** (LAUNCH-NO-TCC-PROMPTS). The
  folders macOS guards (the shared list `cmux-tui/crates/acpmux/data/protected-folders.json`:
  Desktop, Documents, Downloads, Pictures, Music, Movies, iCloud Drive, cloud
  storage, app containers, Mail, Messages, Safari, Calendars, `/Volumes`,
  `/Network`, `/net`) are entered only while the app has Full Disk Access,
  which hostd checks by opening the TCC database (refused, never asked), cached
  30 s. Without it they list locked (`privacy`) and are never touched: each
  path is checked a component at a time, before any stat, case-folded as APFS
  compares names, and the data-volume spelling (`/System/Volumes/Data/…`) is
  folded to the same path.
- **Well-formed paths.** A requested path is absolute or `~`, has no `..` and
  no NUL, and is at most 4 KiB. It resolves one component at a time; each
  prefix and each symlink's target is checked against the privacy list before
  it is followed, at most 40 links. The folder is opened
  `O_NOFOLLOW | O_DIRECTORY | O_NONBLOCK`, its real path (`F_GETPATH`) checked
  again, and read from that descriptor (`folders_tests.rs`).
- **Names, not contents.** `list` returns one folder's names, kinds, sizes,
  dates and locks, at most 20,000 entries (100,000 scanned) per answer, a
  bound on one link frame. File bytes come through `file` (above). Paths and names
  are never logged: only ops, counts and refusal codes.
- **Forgotten.** On the phone, removing a Mac forgets its alert; removing
  this iPhone from every Mac and signing out forget them all.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | It lists folders, for the owner's approved phone, with this Mac's switch on. Opening a workspace there is the same `create-workspace {directory}` a typed path already sends. |
| Mutates or destroys objects the session does not own? | No. Read-only: `opendir`/`fstatat` on a descriptor. |
| Reads local state the remote should not see? | Folder names the Mac app can read, never a protected folder without Full Disk Access, never a prompt. |

## `surface`: streamed simulator tabs (2026-10-22)

A phone streams a Mac phone tab's iOS simulator (PROTOCOL.md `surface`,
verify/simulator-surface.md). This reuses the `browser` trust model; it adds
no new path for a peer and no new trust decision.

- **Who.** Only a paired phone of this Mac's owner opens the channel (the
  same gate as every service). It reaches only a tab the app's own daemon
  lists now as a phone page tab of an open workspace: hostd checks the
  `list-workspaces` answer, and the app checks its own store again before it
  starts a source (`PhoneSurfaceHosts`). No answer from the daemon streams
  nothing.
- **What it sees.** Only the simulator's own framebuffer: SimulatorKit's
  IOSurface of that device, the one the Mac's phone tab draws. No screen,
  window or other app is captured.
- **What it can do.** Every input the Mac's phone tab takes: touches, text,
  keys with their modifiers, scrolling, and the hardware buttons (T45: no
  phone-only key list). Text a US keyboard cannot type (accents, emoji) is
  put on the simulator's pasteboard with `simctl pbcopy` and pasted, as the
  Mac's own phone tab does, so it also lands on that simulator's pasteboard
  (which Simulator.app may sync to the Mac's while it is open). The source
  applies input one event at a time from a bounded queue (256), so a flood
  cannot start more than one `simctl` at once, and at most 64 keys are held
  down at once (`MAX_HELD_KEYS`). A machine peer's viewer keeps the pre-T45
  key and button lists and 4 KiB of text per event (`surface_input.rs`).
- **Lifetime.** The source stops when its tab closes or shows another phone
  (checked at the start, on every input, frame and encode), and hostd hears
  `surface_gone`.
- **Loopback.** The app's source listens on `127.0.0.1` (accept local only),
  with a per-launch secret it gives hostd over stdin, compared in constant
  time. hostd's own host for each tab is on loopback with its own secret, as
  for a browser host.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | Input to the simulator the person already shows in a phone tab, as the Mac's phone tab sends it. |
| Mutates or destroys objects the session does not own? | Only the simulator's UI state, as the owner at the Mac's phone tab could change it. Nothing else on the Mac. |
| Reads local state the remote should not see? | The pictures of that simulator's screen, which the Mac shows in its phone tab. Nothing else. |

## Link transport: TURN over TLS, and no backend relay (`feat-cnx-ios-turntls`)

The WireGuard link's paths are plain UDP, TURN over UDP and, where UDP is
blocked, TURN over TLS on 443 (PROTOCOL.md "WireGuard paths"). The backend's
WebSocket relay of WireGuard datagrams is retired. None of this adds a way
into the Mac: every path carries the same WireGuard tunnel, whose keys came
from the admitted `wg-init` / `wg-resp` exchange.

- **Confidentiality and integrity stay end to end.** WireGuard authenticates
  and encrypts every datagram between the phone and the Mac. TLS to the TURN
  server only hides from the local network that the datagrams are WireGuard;
  the TURN operator sees the same ciphertext it sees over UDP. The TLS server
  name is the `turns:` URL's host, verified against the OS trust store
  (`rustls-platform-verifier`, ring), as are the signaling WebSocket and the
  HTTP API; a certificate the OS does not trust fails the allocation, and the
  dial goes on without that path. The OS store includes any root an MDM
  profile or the person installed, so a company network that inspects TLS
  (PROTOCOL.md "Corporate networks") can read and change this TLS. That gives
  it nothing on the link: WireGuard's keys come from the admitted `wg-init` /
  `wg-resp` exchange and the phone pins the Mac's identity key, so the proxy
  sees the ciphertext, addresses and short-lived TURN credentials it would see
  on the wire anyway, plus the bearer token it already sees in the app's
  URLSession API calls through the same proxy.
- **The system's proxy** carries the link's TCP connections where the
  settings name one (`CONNECT` or SOCKS5), with the user name and password the
  settings hold for it (HTTP Basic, SOCKS5). Those credentials go only to that
  proxy, never to the destination, and are never logged; a proxy that wants
  NTLM or Kerberos fails the dial with a sentence, nothing is retried with
  other credentials.
- **TURN credentials** come only from `/v1/ice` (short-lived Cloudflare TURN
  credentials, 1 h), never stored, and are the same ones WebRTC uses.
- **The TeamHub carries no data** (the session's WebSocket relay, below, is a
  separate object). It drops every binary frame and answers
  `relay_retired` at most once per socket and session every 5 s, naming the
  session. It still admits and forwards signals only between the two
  devices of a session (or to a Mac of the sender's own user), now including
  `wg-endpoints` (a roaming side's new addresses). An endpoint the peer
  learns this way is only a place to send ciphertext to: the tunnel accepts
  a datagram only if it authenticates under the session's keys.
- **Route confirmation** (`reach`) travels inside the tunnel, so only the
  peer can confirm a route; the retired relay marker was authenticated only
  by the backend. An older peer that never sends `reach` makes this side
  trust its authenticated datagrams instead, as before the marker existed.
- **A Mac takes a TURN allocation** only when its STUN servers never answer
  (its network drops UDP) or a debug option asks for one. The allocation
  relays only to the addresses the Mac sends to (TURN permissions), and the
  Mac's tunnel accepts nothing that does not authenticate.
- **Debug "Block UDP", "Proxy only" and "Drop WireGuard"** (`block_udp`,
  `proxy_only`, `drop_wireguard`; simulator `CMUX_MOBILE_DEV_BLOCK_UDP`,
  `CMUX_MOBILE_DEV_PROXY_ONLY`, `CMUX_MOBILE_DEV_DROP_WIREGUARD`, and
  `CMUX_MOBILE_DEV_PROXY` for the proxy itself) only narrow the phone's own
  paths (hostd reads the same variables for its own). A Release build ignores the setting; the
  environment variable is read by the shared Rust core, so it is a test
  hook for whoever launches the app with it, never a way to reach a Mac.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | No. It changes how the tunnel's ciphertext travels, not what the link may do. |
| Mutates or destroys objects the session does not own? | No. A `wg-endpoints` signal is admitted only within its session and changes only that session's candidate addresses. |
| Reads local state the remote should not see? | No. The TURN server and the backend see ciphertext and addresses, as with TURN over UDP and the retired relay. |

## Link transport: the WebSocket relay on cmux's host (API 0.17.0, `cnx-link-https-relay`)

The last way a WireGuard link reaches the Mac (PROTOCOL.md "WebSocket
relay"): WireGuard datagrams in WebSocket messages on the mobile Worker's own
host, for networks that block UDP and every TURN host, or let only real HTTPS
through. Like TURN it adds a way for ciphertext to travel, not a way into the
Mac. Design and history: [docs/cmux-next/phone-link-https-relay.md](../docs/cmux-next/phone-link-https-relay.md).

- **Confidentiality and integrity stay end to end.** The relay forwards
  WireGuard datagrams it cannot decrypt or forge: the tunnel accepts only
  what authenticates under the session's keys from the admitted `wg-init` /
  `wg-resp` exchange. The Worker sees what a TURN operator sees: ciphertext,
  sizes, timing, plus the two device ids it already knows from signaling.
- **Who can join.** Only a device that the caller's own hub (one per user and
  build space) bound to that session at its first admitted signal, with that
  user's Stack token and that device's own relay ticket: a random value the
  hub made for each device of the session and stamped only on the signals it
  forwarded to that device's own signaling socket. Another user, a session id
  no signal opened, and a third device of the same user that names a party's
  device id get `403`, since none of them holds that device's ticket. The
  boundary is as strong as signaling's device identity, not stronger: the
  service has no per-device key, so a client holding the user's token could
  take over a device's signaling socket (closing the real one with 4000) and
  receive its ticket from the next signal. Each device gets one relay socket
  (a newer join replaces it). The object is named by the verified owner key,
  space and session id, so two users or two dev builds never share one.
- **Live sockets end with their session.** The hub closes a session's relay
  sockets when the session ends (`bye`, even to an offline peer, and its 24 h
  TTL, 4001), when one of its devices or the account is removed (4002), and
  the kill switch closes every live socket at its next frame (4003), not only
  new joins.
- **No impersonation.** The relay overwrites the frame's peer field with the
  sender's authenticated device id; a receiving side drops frames that name
  anyone but its session's peer. Frames go only to the other party's socket.
- **Route confirmation stays in the tunnel.** `reach` still travels inside
  WireGuard, so the relay can never confirm a route (the retired relay's
  marker was authenticated only by the backend, which is why it went).
- **Bounded.** Frames are 16 KiB at most, `datagrams` only, rate limited per
  socket (1500 frames, 8 MiB a second) and per user: what a socket relays is
  granted by the user's hub (64 KiB, doubling to 1 MiB per grant) from one
  budget across all of that user's sessions (480 MiB a minute by default),
  so opening more sessions buys no more bandwidth. The budget fails closed: a
  refusal holds for the hub's retry-after and a hub error grants nothing for
  1 s, so neither an over-budget sender nor an overloaded hub gets frames
  through or one hub call per frame, and the budget survives a hub wake. The
  relay object keeps no storage. `LINK_RELAY_MODE=off` refuses every join (`503 relay_off`) and
  closes live sockets; clients then fall back to their other paths and report
  the relay as off.
- **Debug "Relay via cmux (HTTPS) only"** (`force_relay`, simulator
  `CMUX_MOBILE_DEV_FORCE_RELAY`) only narrows the phone's own paths, like
  Block UDP.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | No. It changes how the tunnel's ciphertext travels, not what the link may do. |
| Mutates or destroys objects the session does not own? | No. A join admits only the session's two devices, and a `wg-relay` signal is admitted only within its session. |
| Reads local state the remote should not see? | No. The Worker sees ciphertext, sizes and the two device ids, as TURN sees ciphertext and addresses. |

## Link transport: Tailscale only (`feat-cnx-ios-tailscale-only`)

Settings → Transport → **Tailscale only** carries the link over the person's own
tailnet (PROTOCOL.md "Tailscale-only links"): one plain TCP connection from the
phone's tailnet address to a one-session listener on the Mac's, through the
Tailscale app's VPN. cmux's own WireGuard, STUN, TURN and ICE never run. Neither
cmux mode installs a VPN configuration (the built-in WireGuard is userspace); this
mode only keeps cmux's own tunnel off.

- **Who may connect.** The dial is still admitted by the hub and hostd like any
  other (`fromUserId` is the Mac's own user, else `bye not_admitted`). The Mac
  opens the listener only for that admitted session, on its tailnet addresses
  only (100.64.0.0/10, fd7a:115c:a1e0::/48), with an OS-chosen port, for at most
  30 s, and closes it once the link and its input lane are taken. A connection
  must come from a tailnet address and present the session's 32-byte random
  token (sent phone → Mac through the hub, never shown) within 5 s; a wrong one
  is closed, and 16 bad ones close the listener. A token is good for one session.
- **What the link may do is unchanged.** The first channel is still `auth`
  (pairing, Mac identity pin): a connection that passes the token but is not a
  paired phone gets `unpaired` on every channel, exactly as on WireGuard.
- **Confidentiality and integrity come from Tailscale.** The TCP bytes are not
  encrypted by cmux; Tailscale's WireGuard encrypts them between the two
  devices' nodes. Anyone the person lets onto their tailnet can reach the
  listener's port during those 30 s, but not without the token, and not past
  `auth`. The hub sees the token (as it sees `wg-init` keys today): a hub that
  also sat on the person's tailnet could connect, and still not pass `auth`.
- **Fall back to WireGuard** (off by default) dials the built-in transport when
  Tailscale is off on either side; it is the same WireGuard path as the default,
  nothing new.
- **Debug `CMUX_MOBILE_DEV_TAILSCALE=on|off`** only changes what the phone
  believes about its own Tailscale state (Settings row, dial refusal); it is
  compiled out of Release.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | No. It changes how the link's bytes travel, not what the link may do; `auth` still gates every channel. |
| Mutates or destroys objects the session does not own? | No. The listener serves one admitted session and closes. |
| Reads local state the remote should not see? | No. The hub sees a random token and `ip:port` tailnet addresses, which reveal no more than `wg-init` endpoints do. |

Decision for the person (Leo, `tbd-leo`): whether a link may rely on Tailscale's
encryption instead of cmux's own. Recommendation: yes, as an opt-in mode the
person picks, since Tailscale's WireGuard gives the same guarantees between the
two nodes and pairing still authenticates the phone.

## Media lane: browser video as RTP (WebRTC track or WireGuard UDP)

The media lane (PROTOCOL.md "Media lane") adds a way for bytes to travel, not
a way into the Mac. It is not a service and it opens nothing on the Mac.

- **Who reaches it.** Only the link's own peer. On WebRTC the lane is a track
  on the link's peer connection (the same DTLS keys). On WireGuard it is
  overlay UDP port 7422 inside the session's tunnel: the tunnel's keys came
  from the same admitted signaling exchange as the link (`wg-init` /
  `wg-resp`), the tunnel routes only the peer's overlay address, and the
  carrier also drops any datagram from another address or SSRC. No SRTP is
  added there because WireGuard already authenticates and encrypts each
  datagram; nothing listens on a real network interface.
- **What it sends.** Nothing until a `browser` channel claims it, and that
  channel is behind pairing like every other service (`auth` first). The
  lane carries only the claimed tab's encoded frames: the pictures the same
  channel would carry without the lane.
- **What the phone can send on it.** RTCP only: NACK, PLI, FIR, TWCC and
  receiver reports. A NACK makes the Mac resend a packet it sent to that same
  phone (at most 3 times); PLI and FIR make the claimed tab's encoder produce
  a keyframe (at most every 250 ms); TWCC lowers or raises that tab's bitrate.
  RTP from the phone is dropped. None of it reaches the browser host as input,
  and none of it names a tab, a file or a command.
- **Roaming** reuses the tunnel; the lane is never negotiated again, so a
  network change cannot attach it to anyone else.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | No. It moves the encoded frames of a tab the paired phone already opened; its RTCP only paces and repairs that stream. |
| Mutates or destroys objects the session does not own? | No. A keyframe request or a bitrate change affects only the claiming tab's encoder. |
| Reads local state the remote should not see? | No. Only frames of the phone's own tab, which the `browser` channel would carry anyway. |

## `daemon`: agent tabs and tab create, close and select

Added by `feat-cnx-ios-dataflow` so tabs made on the phone are real tabs of
the Mac.

- **Terminal and browser tabs**: `new-tab {pane, cols, rows, cwd?, …}`,
  `new-browser-tab {url, pane}` (any scheme) and `close-surface {surface}`,
  with every field the Mac app sends. When the phone names no folder, hostd
  adds the Mac's own choice to its `new-tab`, the folder of that pane's
  active tab (else another tab of the pane, else of its workspace), from the
  daemon's own `list-workspaces` (`pane_folder`), so the terminal opens where
  the person's other terminals in that workspace already are, as one made on
  the Mac does. Selecting a tab stays on the phone (it remembers the last tab
  per workspace): the phone app does not send `select-tab` or `report-focus`
  for its own navigation, so the Mac's view doesn't move under the person
  sitting at it. That is the phone app's choice; hostd forwards both.
- **Close Tab in one round trip** (trace-ios; Leo, 2026-11-25: "are we also doing more work on
  perf while we're here? for the app especially?"): `close-tabs {surfaces, end_terminals}` is the
  same as `close-surface` followed by `close-terminal` of each terminal whose views all close,
  done in one daemon commit (`batch-close-v1`); `end_terminals` ends only terminals no other view
  keeps. A Mac that refuses it gets the old two commands.
- **Trace id (`_meta`)**: any line command may carry `_meta: {"traceId": ID}`, the W3C trace id
  that ties the phone's spans to the Mac's (cmux#55505's format). The daemon ignores it. It grants
  and reads nothing.
- **Agent chat tabs:** `new-conversation-tab` takes every field the Mac app
  sends. hostd sets `agent_session.host` to this Mac's own `install:<id>`
  (`CMUX_MOBILE_AGENT_TAB_HOST`, supplied by the app's
  `AgentTabStore.localHost`), so the tab belongs to this Mac's acpmux and
  shows in the Mac app as its own chat; without it (an older app) the command
  is refused `unavailable`. The session behind the tab is created over the
  phone's `acpmux` lane with `session/new`, which acpmux serves as for the Mac
  app (Full access on) or under the Web rules (Full access off).
- **Starting an unbound agent tab's chat** (ask-76b8e41001; Leo, 2026-11-18: "you should be able
  to just start the chat right there"): a New Agent Chat tab the Mac made that nobody wrote in has
  no session. Its first send on the phone starts the session over `acpmux`, then binds the tab to
  it with `bind-conversation-tab-session {surface, session, expected_session: null}`. The
  daemon's compare-and-swap refuses a tab that already has a session
  (`conversation_tab.session_conflict`), so a phone never takes a chat away from a tab, and the
  daemon refuses a tab whose chat another machine starts (`machine:` host). Since 2026-11-28 the
  phone app no longer sends this command (#47551's phone start was undone).

## `daemon`: terminal agents in the Feed

The Feed shows events of agents that run in terminal tabs (Codex, Claude Code)
from the daemon's notification ledger, as the Mac's notifications panel does.
It uses `subscribe` (the `notification` event), `list-notifications {limit}`
(read the ledger) and `ack-tab-notifications {surface}` (mark a tab's
notifications read when the person reads them on the phone). The activity
stream, the session journal and `notification-reply` pass too, as for the Mac
app. Rule 2 answers:

- Executes commands or opens content: a question or an approval in a
  terminal agent's TUI, and a finished turn's reply, are answered by typing
  into that terminal (below).
- Mutates objects the session does not own: the read mark is the person's
  own, on their own tab, the same mark the Mac's panel sets.
- Reads local state: the notification titles and bodies the Mac already shows
  for the person's own tabs. Agent hooks redact prompt text before the
  journal accepts it, so the body is at most the tool an approval waits on.
- Rule 6: `allows_the_terminal_feed` (policy) covers these exact lines.

### Terminal agents' texts and the Feed reply to a terminal agent (`feat-cmux-next-terminal-agent-feed`)

A terminal agent's Feed card now shows what a GUI chat's shows. Its prompt,
its whole last answer, or a failed tool's error text ride on the daemon's
live `notification` event (`id`, `prompt`, `message`). They are kept in the
daemon's memory only, as the banner's `preview` already was: not in the
ledger, the journal, a log or any daemon file. The behavior test
`a_finished_turn_notification_carries_the_whole_prompt_and_answer_for_the_feed`
checks the daemon's folders after a checkpoint. The texts are up to 4000
characters each. The phone keeps them in its own Feed archive, as it keeps a
GUI chat's preview. That includes a failed tool's error text, which, like the
Mac's own banner, is not redacted: error output can name a path or a value
the agent printed. They never go into a push. The phone reads the texts
through the `subscribe` it already had. No command was added.

**Feed reply to a terminal agent.** A finished turn's card or an error's card
takes a typed reply. The phone types it into that terminal's agent and
submits it, as the Mac's `notify --reply` banner does (paste, then Return as
its own key). It uses only lines the phone's terminal keyboard already sends:
`identify` (for the daemon's capabilities), `process-info {surface}`, then
one `send {surface, text, paste: true, submit: true, expect_foreground,
expect_agent: {session}}`. Policy test: `allows_the_terminal_feed_reply`.

Who may reply:
- **Owner only.** The paired owner's phone can reply, over its own approved
  link (device key, owner-only admission, "Who the peer is"). The reply goes
  to the item's own Mac, never another linked Mac
  (`LiveCoordinator.terminalFeed(macID:)`), over that Mac's current daemon
  connection. A write is refused if the connection changed while the reply
  was on its way (`connectionSerial`). After a reconnect, the phone reads the
  ledger again before it allows a reply.

When a reply goes in: the phone checks first (`TerminalFeed.reply`), then
the daemon checks again right before the write. The phone's view can be a
moment old, so the daemon checks are the guarantee.
- **The daemon.** `send-expect-agent-v1` (`cmd_terminal_io.rs`), checked
  just before the write, in one command with no gap between the text and
  Return (`submit`):
  - **Foreground program.** It must still be the foreground program
    (`expect_foreground`, its full path). So text never lands in a shell
    that took the terminal back, or in another program.
  - **At its prompt.** The terminal's agent must be `idle` or `done`
    (`expect_agent`). Typed text, or the Return, would otherwise answer
    something else: refused while it works, or while it is blocked on an
    approval or a question. Those are answered in the terminal.
  - **Same session.** The agent must be in the harness session that
    posted the event (`expect_agent.session`, the event's `session`). A
    new session in the same terminal, after a restart or `/clear`, is
    refused.
  - **Older Macs.** A Mac whose daemon lacks `send-expect-agent-v1` takes
    no reply from the Feed. The phone asks `identify` first.
- **The phone**, before it sends:
  - The event must still be its terminal's newest. A later event means the
    agent moved on.
  - The terminal must still run an agent of the same harness.
  - The foreground program must not be a shell.
  - The reply's control characters are dropped, except line breaks and
    tabs. An escape inside a paste would end the paste early and send the
    rest as keys.
  - One reply at a time per card.
  - A link that drops after the send went out says the reply may have
    arrived, so it is not typed twice.

Rule 2 answers:
- **Executes commands?** It types text into a program's input, which the
  phone's terminal view already allows on any of the person's terminals. The
  reply narrows that: one terminal, one waiting agent, a program that is not a
  shell.
- **Mutates objects the session does not own?** No. The terminal is the
  person's own.
- **Reads local state?** The agent's own prompt and answer, which the person
  sees on the Mac's screen and in its banner.

This is not a trust-policy change. A paired phone could already type into
these terminals. The notification reply (`cmux.terminal.reply`,
`notification-reply`) is a different path: "Notification replies" below.

### Answering a terminal agent's question from the phone (`rich-push-termq`)

A terminal-hosted Claude Code AskUserQuestion is answered from the Feed card or
its notification by typing the answer into that terminal. It adds no command:
the phone uses `read-screen {surface}` and `send {surface, bytes}`, which its
own keyboard already uses on the person's terminals.

- Where the question comes from: the agent hook reads the tool input before
  redaction and sends it beside the journal event (`live_question`); the daemon
  keeps it in memory only while the agent waits (never the journal, the ledger,
  the database or a log; `an_agent_question_reaches_the_notification_and_its_row_in_memory_only`
  checks the state folder). A program's OSC notification never carries a
  question; a program that runs the agent hook helper itself can post one, which still
  only lets the person's chosen option numbers and printable text reach that terminal (`a_terminal_agent_question_pushes_as_a_question`).
- What is typed: only keys that select the person's chosen options
  (`TerminalQuestionKeys`): option numbers, Tab, arrow-down, Return, Escape,
  and "Other" text limited to printable characters, so a free-text answer can
  never press Return, an arrow or Escape it was not meant to.
- Where it is typed: only while `read-screen` shows this question with each of
  its options at its own number. A terminal that moved on (a shell, another
  prompt, another question) gets nothing, and the card says so.
- Which question: a notification answers only the question it was sent for (its push is
  named by a hash of the question and its options; the phone types only while that question is pending), never a
  newer one on the same tab.
- When: a notification's answer is a foreground action (the app is open and
  the phone unlocked, the iPhone's own protection of its owner).
- Residual: the screen check reads text, so an agent that draws a lookalike
  question screen in the same terminal could receive the keys; they are still
  only the person's chosen option numbers and printable text, into a terminal
  the person already types into from the phone.

### Answering a terminal agent's approval from the phone (`feat-cmux-next-terminal-feed-content`)

A terminal-hosted Claude Code permission prompt ("Do you want to proceed?") is
answered from its Feed card with any option the dialog shows (**Allow once**,
the lasting grant, **Deny**), the same way a question is: by typing on that
terminal's approval screen. It adds no command: the phone uses
`read-screen {surface}` and `send {surface, bytes}`, which its own keyboard
already uses on the person's terminals.

- Where the approval comes from: the agent hook reads Claude Code's
  `PermissionRequest` tool input before redaction and sends `{harness, tool,
  command?, target?, description?}` beside the journal event
  (`live_approval`); the daemon keeps it in memory only, on the
  notification's `list-notifications` row, while the agent is blocked on it
  (never the journal, the ledger, the database or a log). While the daemon
  cannot be reached, the hook's private per-agent queue (`hook-spool/`,
  owner-only, deleted once the daemon answers) holds the request line with it,
  as it already does for `live_prompt`, `live_reply` and `live_question`. It leaves when the
  agent works, idles or ends (`an_approval_leaves_the_ledger_row_once_the_agent_moves_on`).
  Only Claude Code's (`claude`, `claude-code`) and never for AskUserQuestion
  (its own card) or ExitPlanMode (a plan review keeps "Answer in Terminal").
- What is typed: one key, for any option the dialog shows. Allow once is `1`
  (Claude Code's "1. Yes"); a lasting grant ("Yes, and don't ask again",
  "switch to auto mode") is its own number, as on the Mac's screen; Deny is
  Escape (its "No" / "Esc to cancel"). The phone offers every option, as for
  agent chats (T45).
- Which approval: right before typing, the phone makes its own
  `list-notifications` request for this answer (never its last read, nor a
  coalesced read that may not run) and goes on only while this very row still
  carries this very approval (the agent still blocked on it). A failed read
  types nothing.
- Where it is typed: only while `read-screen` shows Claude Code's approval
  dialog at the bottom of the screen: from the last horizontal rule above
  "Do you want to" down to "Esc to cancel" as the last line, with "1. Yes" as
  the row under the question. A command must show in full above the question
  (spaces and line breaks ignored, so a wrapped command still matches; the
  first 400 characters of a longer one); a file's name must be in the question
  ("Do you want to create todo.txt?"). The transcript above the dialog never
  counts, so a stale card can never answer a newer approval, even one whose
  command starts the same way. An approval the dialog cannot be told by (no
  command and no file: an MCP tool, a URL) gets no buttons and keeps "Answer
  in Terminal". A terminal that moved on gets nothing, and the card says so.
- Who: the paired owner's phone only, over its approved link (the same
  admission as the terminal keyboard and the Feed reply).
- Residual: as for questions, the screen check reads text, so an agent that
  draws a lookalike approval screen in the same terminal could receive the
  key; it is still one key into a terminal the person already types into
  from the phone.

## `acpmux`: agent chats in the person's workspaces (`feat-cnx-ios-agentcwd`, in `feat-cnx-ios-parity`)

Since T45 the owner's phone with Full access on starts an agent chat in any
folder, as the Mac app does: acpmux serves its `session/new` as the Mac app's
own connection, so no Web root applies. The Mac's own rules still apply to it
as to the Mac: the folder's trust question comes first (the phone can answer
it), and the home folder asks "Start in your home folder?" where the Mac's
pane asks it.

The Web roots below still decide where every other Web client starts a
chat (a browser on the dashboard token, a phone whose Full access the person
turned off). acpmux's remote guard (`acpmux/src/server/remote_guard.rs`,
`web_roots`) lets such a connection start a session only below `webRoots`
(config.json), a known project (the folder of a session acpmux already has),
or a folder of the tabs the Mac's daemon lists now. The Mac app hands acpmux
those folders on its person connection (`_acpmux/workspace_roots_set`, kept
in memory only, the same connection and person proof as the phone
approvers). It sends none while iPhone connections are off or nobody is
signed in, and an empty list when they turn off. `/`, the home folder and
every folder above it are dropped, and paths are canonicalized (symlinks,
`..`) before the check.

- **Tests:** acpmux `tests/workspace_roots.rs` (refused before; only the
  person sets the list; `/` and home dropped; the folder and a folder below it
  pass; elsewhere, a symlink out and `..` out are refused; cleared refuses
  again).
- **Turning it off:** the Mac app sends an empty list when iPhone connections
  turn off or the account signs out, reconnecting once to deliver it
  (`MobileHostApproverSync.rootsClearPending`); the list is memory only and goes with
  acpmux.
- **What stayed refused until 2026-12-05** (lifted by "A paired phone has the Mac app's own
  powers" at the top): the phone sent no `cwd` to the daemon, no
  command, argv, env, mode or permission policy other than `ask`; opencode and the
  codex-acp adapter were refused families (`web_modes.rs`; Codex on the app-server
  bridge starts in its asking mode, round 2); MCP servers stay empty. On a Mac
  older than the app tab start, the phone's own guard says why before it asks: a
  workspace whose folder is the home folder (or above) gets "Agent chats start in
  a project folder" instead of acpmux's refusal (`LiveWorkspaceCreationBackend.isHomeOrAbove`).
- **New Agent Chat in any folder (2026-12-05):** on a Mac with the app tab start
  (`agent-session-start-app-tab-v1`) the phone refuses no folder. It makes the
  workspace and its unbound chat tab, and the chat's first send names the folder
  (absolute; `~` is spelled out from the Mac's own workspace folders) to the Mac's
  daemon, `agent-session-start {surface, cwd, home_confirmed?}`. The daemon judges it
  exactly as for the Mac's own pane (`agent_session_start_app_tab.rs` `app_tab_folder`):
  a folder that exists starts there, the home folder only after the person answers
  the Mac's "Start in your home folder?" in the chat, `/` and the folders above home
  never, and the folder's trust question still comes first, as on the Mac. No acpmux Web root is
  widened: the start runs on the daemon's link that names the phone (the `daemon` section above),
  so acpmux applies the phone's own Full access to it: on, as the Mac's own start; off, under the
  asking policy and the Web folder roots; removed, refused. This gives the phone nothing new: it
  can already open a terminal workspace in any folder (Browse Folders…) and run the agent's CLI
  there.

### A workspace with no folder: its own private folder (I17, 2026-12-03)

A workspace with no terminal tab (or only one in the home folder) gave the phone no folder, and
the phone told the person to open a terminal tab first. The Mac's own New Agent Chat starts such
a chat in the workspace's private agent-home folder, `<data folder>/cmux-next/agent-home/<workspace
key>`, which it makes (owner-only, marked made by cmux). The phone now does what the Mac does:

- It asks the Mac's daemon where the chat starts: `workspace.agent_start.get {workspace}`, the
  one rule the Mac reads (`state/agent_start.rs`: the chosen folder, a terminal's project folder,
  else the agent-home folder; never home), with the fields the Mac sends.
- acpmux makes the folder as the app does: every folder at or under the base a real folder, never
  a symlink; the missing ones made 0700; the folder this user's; the made-by-cmux marker written
  (`server/remote_guard/agent_home_folder.rs`). For a Web client (Full access off, the dashboard
  token) the remote guard admits a `session/new` whose `cwd` is exactly such a folder (a direct
  child of the agent-home base named by a workspace key, `[A-Za-z0-9_-]`, 1 to 128) outside the
  Web roots.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | An agent starts in an empty private folder cmux made for that workspace's chats, under the chat's own mode and policy, as on the Mac. |
| Mutates or destroys objects the session does not own? | It can make an empty owner-only folder under the agent-home base, named by a workspace key. It replaces or follows nothing (a symlink anywhere refuses it). |
| Reads local state the remote should not see? | The folder holds only what that workspace's chats wrote there. |
| Whose objects? | The person's own workspaces. |

- **Tests:** acpmux `tests/remote_guard_agent_home.rs` and `agent_home_folder.rs`'s unit tests;
  cmux-mobile-host `a_phone_reads_where_a_workspaces_new_chat_starts_and_names_no_folder`;
  CmuxMobileLive `NoFolderAgentStartTests`.

## Parity with the Mac app's tab and workspace actions (`feat-cnx-ios-parity`)

`verify/parity-mac/` lists every Mac action and the phone's state. These
actions send the lines below:

| Phone action | Line it sends | Rule 2 notes |
| --- | --- | --- |
| New Agent Chat | acpmux `_acpmux/harnesses`, `_acpmux/models` (reads), `session/new` (harness, mode, policy and folder, as the Mac's New Tab sends them), `session/set_model` on the phone's own new session; daemon `new-conversation-tab` (host set by hostd) | The catalog read is the one the handoff sheet already made. A Claude chat the Mac started takes the owner's own paired phone's prompts, stops, answers, model and mode, as the Mac's do (acpmux D13: a live `phone` credential, which the Mac app issues for each phone it paired; removing the phone revokes it). With Full access on (the default) the phone has the Mac app's rights in it; with it off, the user's own Claude permission rules run in a turn it sends and acpmux's Web rules hold it (Leo, 2026-11-14: "chat writable in both directions"). Any other client is refused with `remote.local_claude_session` and `action: new_chat`. |
| Rename Tab… | `rename-surface {surface, name}` | The person's own tab; the name is text the daemon shows. |
| Duplicate Tab | `new-tab {pane}` (folder chosen by hostd, `with_pane_folder`), `new-browser-tab {url, pane}` | Same as New Terminal and New Browser Tab. Agent chats have no duplicate. |
| Drag to reorder tabs | `move-tab {surface, pane, index}` | Position only, within the person's workspaces. |
| New Workspace in a recent folder | `new-workspace {name}`, then `send {surface, text: "cd '<folder>' && clear\n"}` into the new terminal | The same input the person can type into any phone terminal. The folder is single-quoted, and a folder with any control or format character (DEL, ^U, ESC, line separators), a backslash or `!` is never typed, since a shell's line editor acts on those inside quotes (`foldersThatCouldEditTheLineAreNeverTyped`): shell safety, not a phone limit. |

Tests: CmuxMobileKit `WorkspaceTabsSourceTests` (`agentChatsAreOneModelAgnosticEntry`,
`newAgentChatWithOpensTheChooser`, `aKindTheMacCantOpenStaysWithItsReason`,
`renameDuplicateAndMoveTabs`), `AgentCatalogTests`, `WorkspaceFolderTests`,
`TabNoticeTests`.

## Workspace pins, order and Clear All Notifications (`feat-cnx-ios-parity2`)

Parity round 2 added the Mac's workspace pin, color, order, bulk close, read
marks and Clear All Notifications to the phone. It sends the lines the Mac's
sidebar sends: `set-workspace-metadata {color | pinned | marked_unread}`,
`ack-tab-notifications`, `close-workspace`, `move-workspace`, `list-personal`,
`set-personal-workspace` (any field the Mac sends, `group`, `theme` and
`browser_profile_id` included), and the `cmux.protocol/2` operations
`notification.clear`, `sidebar_layout.get`/`.update`, `sidebar.get`,
`sidebar.pin`/`.unpin`, on any of the person's machines and sessions (T45).

hostd checks a `cmux.protocol/2` line only for identity ("`daemon`" above):
the envelope carries no `origin` claim and no launch `credential`, and hostd
sends on the object it checked, serialized again
(`Verdict::Rewrite`), so a duplicate key cannot mean one thing to hostd and
another to the daemon. A refusal is a v2 failure response
(`origin.forbidden`, reason `phone_policy`).

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | What the Mac's sidebar does. |
| Mutates or destroys objects the session does not own? | Only the person's own sidebar organization, on any of their machines, as the Mac's sidebar edits it. |
| Reads local state the remote should not see? | The person's own sidebar organization (order, groups, pins, room names, per-workspace themes). |
| Origin | The daemon gives the phone's lane origin `agent`. The operations above are not user-only (`USER_ONLY_OPERATIONS`), and a phone's line carries no origin claim. |

- **Pin from the phone** sends the legacy flag (`set-workspace-metadata
  {pinned: true}`). A Mac whose sidebar has pinned tiles turns a flagged
  workspace into its tile and clears the flag
  (`SidebarLayoutService.migrateLegacyPins`).

## Workspace archive (`feat-cmux-next-ios-archive-pin`)

The phone follows the Mac's archived workspaces and members pinned inside their group, and offers the Mac's
Archive Workspace / Unarchive Workspace. It reads both marks from the sidebar document it already reads
(`sidebar.get`, each item's `extra.archived` and `extra.pinned`), and sends the line the Mac's own row menu sends
(`SidebarDocStore.setArchived`): `sidebar.apply {ops: [{op: "archive" | "unarchive", items: [item]}]}`.

hostd forwards a phone's `sidebar.apply` only with exactly one op, `archive` or `unarchive`, of exactly one
workspace item (`itm_w_<session>_ws_…`), with no other field and with its idempotency key
(`machine_policy::archive_item`). Like `sidebar.pin`, the item is checked against the Mac's live workspaces of
this session first (`Ownership::DocumentWorkspaceItem`). Every other reducer op (`move`, `item.remove`,
`machine.forget`, a reset, a group or section) stays refused. Pin on a grouped workspace is the existing
`sidebar.pin`: the Mac's reducer pins a group member inside its group.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | No. Archive only marks the item and moves it to the end of its own list; the workspace stays open on the Mac. |
| Mutates or destroys objects the session does not own? | Only the person's own sidebar organization, one live workspace of this Mac at a time, as the Mac's row menu does. Unarchive puts it back. |
| Reads local state the remote should not see? | Nothing new: the marks are in the `sidebar.get` reply the phone already reads. |
| Origin | The phone's lane has origin `agent`; `sidebar.apply` is not user-only (`USER_ONLY_OPERATIONS`), and a phone's line carries no origin claim. |

- Tests: `machine_policy_tests::a_phone_archives_and_unarchives_one_workspace_and_nothing_else` (Rust),
  `SidebarDocumentMarksTests`, `WorkspaceArchiveCreatorTests` (kit).

## Workspace groups (`feat-cnx-ios-parity3`)

Parity round 3 shows the Mac's workspace groups in the phone's Workspaces list
and adds the Mac's group actions. On a Mac with personal order the Mac's
sidebar keeps groups as the person's own rows in the home session and changes
them with `cmux.protocol/2` state operations
(`StateResourceClient+Groups.swift`); the phone sends the same ones, with the
fields the Mac sends: `workspace_group.create`, `.update`, `.delete`, `.move`
and `workspace.place`, for groups of any of the person's machines. Every group
action of the Mac's sidebar is the phone's too (T45): Move Workspace Group Up
/ Down, the group icon, Pin/Unpin Group, New Workspace in Group, Close All
Workspaces in Group, Group Selected Workspaces, and moving a group to another
room or window, as the phone's UI adds them.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | No. A group name is stored and drawn as text in the Mac's sidebar (the same field the Mac's own rename writes). |
| Mutates or destroys objects the session does not own? | Only the person's own sidebar organization. Delete removes the group record and leaves its workspaces open; the Mac records it in its closed history, so Reopen Closed brings it back. |
| Reads local state the remote should not see? | Nothing new: groups, rooms and room pins come from `list-personal`. |
| Origin | The phone's lane has origin `agent`; none of these is a user-only operation (`USER_ONLY_OPERATIONS`), and a phone's line carries no origin claim. |

- Live (round 3, rig `cmux-mobile-p3-153f3482`): every group action read back from the Mac's
  `list-personal` (`verify/parity-mac.md`, `groups`).

## `acpmux`: allowing a peer's prompt from the phone (cmux#37301)

A chat this Mac opened on one of its acpmux peers (`--host`) asks for approval on
the peer, and the peer checks the person, not this Mac. The Mac app's own key was
already enrolled there (`acpmux host enroll`, the peer's `mac-approvers.json`);
now the phones this Mac pairs are enrolled with it, so a paired phone can give the
same one-time Allow.

The trust rule:

- **Who enrolls a phone.** Only `host enroll` or `machine doctor --fix` run on this
  Mac, over the person's own ssh, as for the Mac's key. No RPC adds a key on the
  peer. It enrolls exactly the phones this Mac's app pairs (their public approval
  keys, from `_acpmux/approvers_set`), each under
  `phone:<12 hex of SHA-256 of this Mac's device id>:<phone id>`, and removes ids
  under that prefix that this Mac no longer pairs; another Mac's phones are left alone.
- **What a phone signs there.** The enrolled Mac's message
  (`acpmux-mac-approver-decision-v1`): the peer's daemon run, the phone's id there,
  the session, the permission, the tool call, the option, the nonce, the expiry
  (at most 300 s) and the answers digest. The phone signs it only after the person
  unlocks the approval key, as for its own Mac's prompts. The phone refuses to sign anything but a one-time
  allow for a peer, before asking for the key.
- **What it counts for.** A one-time allow of a tool's ask, a question or the
  folder-trust card, once (the peer's spent nonces): never a lasting allow, a plan
  or a mode switch. This is the peer's rule for every remote signer, the Mac
  app's own key included (`signPeerAllow` signs only a one-time allow), so it
  is not a phone-only limit; on its own Mac the phone answers with every
  option.
- **Removal.** Unpairing a phone here takes it off a peer at the next `host enroll`
  or `machine doctor --fix` (doctor warns until then); `host approvals rm ID` on
  the peer removes it at once, and `host approvals unenroll PEER` takes this Mac's phones with it. Unenroll first reads the peer's list. If it can't (or it can't tell this Mac's phones from another Mac's), it changes nothing and says so.
- **Unowned objects and local state.** The peer counts the signature only for its
  own pending prompt; the phone reads nothing new, and the Mac forwards the answer
  unchanged.

## `acpmux`: messages larger than one link frame

The link splits a write above 256 KiB into several data frames. hostd now
joins the frames of one phone message until they parse as one JSON value
(`MessageAssembler`, at most 32 MiB) before it sends one WebSocket message,
so a prompt carrying an image reaches acpmux whole. A frame sequence that is
not JSON closes the channel with `bad_request`. This adds no new method and
does not change acpmux's own guard.

## `acpmux`: one zstd stream per channel (`zstd-stream-v2`, 2026-12-18)

A phone that lists `zstd-stream-v2` in the channel's `compressions` gets every
acpmux message from the Mac through one zstd stream kept for the channel's
life (PROTOCOL.md "acpmux compression"). It adds no method and changes no
policy: hostd compresses what acpmux sends this phone, after its exposure
filter. Three things to know:

- **Size hints across messages.** Like WebSocket permessage-deflate's context
  takeover, a message that repeats something earlier on the channel comes out
  smaller. The plaintext and the sizes of the compressed messages are only
  visible inside the WireGuard tunnel, which is end to end between the phone
  and the Mac; outside it, datagram sizes were already content-dependent with
  per-message deflate. The stream carries only the Mac's messages to the
  phone, so the phone cannot mix chosen text with the Mac's secrets in one
  context (the CRIME/BREACH shape), and no relay or Worker sees either.
- **Decoder bounds.** The phone's reader (Rust, cmux-mobile-link
  `stream_zstd.rs`) refuses a window over 16 MiB, a text over 64 MiB, a zstd
  length past zstd's bound for its text, and any envelope that does not decode
  to exactly its stated length; a refusal closes the channel. A data frame is
  only kept when it comes in: the reader decodes one envelope per call, as the
  channel's reader takes messages, so a frame packed with envelopes that each
  expand to 64 MiB (about 2 KiB each on the wire) costs one 64 MiB message at a
  time, never the frame's whole expansion. So one channel decodes at most a
  16 MiB window and one 64 MiB message at a time on the phone, the same message
  bound as before (review of 2026-12-19).
- **Before the pairing check.** The reader decodes a message whole before the
  Swift joiner sees it, so a held channel's byte budget
  (`AcpmuxConnection.heldByteLimit`) applies to what is kept, not to the one
  decode: a peer that never passes the check can make the phone decode one
  message of at most 64 MiB before the channel is cut off, where a deflate
  envelope was refused by its header. The bound is the one every answer to the
  phone's own requests already had.

## `upload`: phone attachments into this Mac

`upload {name, size, cwd?}` writes the bytes that follow into one new file
and answers `{"path","size"}`. A refusal is answered with
`{"error","message"}` and the channel closes with that code. The phone uses
it for terminal attachments, where the real path is inserted into the
composer and Return is never pressed, and for agent chat files, which are
sent as an ACP `resource_link` to that path.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | No. It creates one regular file. Nothing is executed, opened or indexed. The file mode follows the umask, without the executable bit. |
| Mutates or destroys objects the session does not own? | It never overwrites. The bytes go to a hidden `.<uuid>.part` file created with `O_EXCL`. That file is hard-linked to `<name>`, or to `<name> 2`, `<name> 3` and so on when the name is taken, and only then removed. A short or long upload removes the part and leaves nothing. The name is reduced to its last path component. Separators, `:` and control characters are replaced, leading dots and spaces are trimmed, and the name is cut at 120 bytes (`safe_file_name`). The size is declared first, with no cap (attachments take files of any size), and the bytes stream to the part file as they arrive. Receiving more than the declared size, or fewer before the channel ends, is refused. |
| Where can it write? | With `cwd`, any existing folder the Mac app can write (T45); a folder macOS guards only while the app has Full Disk Access or one of the Mac's tabs is in it, so no privacy prompt reaches the Mac. A machine peer's `cwd` must be the folder of one of the Mac's tabs, as before T45. The file goes to `<cwd>/.cmux/attachments/phone-<link session>/`, next to acpmux's own attachments, so the workspace's agent can read it without leaving its folder. hostd canonicalizes that folder again after creating it, so the file lands where the path says. Without `cwd`, the file goes to `<CMUX_MOBILE_STATE_DIR>/uploads/<link session>/` (mode 0700). |
| Reads local state the remote should not see? | No. The reply contains only the path of the file the phone just wrote. |

- **Rule 6 (tests):** `upload_names_are_safe`, `publish_never_replaces`, and
  the `upload` cases in `tests/host.rs`: a plain upload, a workspace folder, a
  folder that is no tab's, and
  `an_upload_past_the_old_100_mib_cap_is_saved_whole` (no size cap).
- Resumable uploads (`upload_id`) use the authenticated device identity across
  link sessions. Parts stay inside the authorized publish directory in a
  device-keyed `.parts-<sha256(device)>` directory (0700); files are 0600.
  The staging directory cannot be a symlink. Knowing another device's upload ID
  does not permit resuming or truncating its bytes. Cleanup visits only that
  device's staging directory, never the publish directory's parent.
- Completion receipts bind the upload ID, declared name and size to the published
  inode and content digest, including uploads satisfied by deduplication. A retry
  after a lost final reply returns the same path without another copy. Publication
  interrupted before its receipt is recovered by matching the retained part inode. Receipts expire with partial uploads after 24 hours; replaced files are
  refused, as are same-inode content changes. Receipts are written atomically.
  `upload_completion_recovers_interrupted_publication_and_checks_bytes` covers
  crash recovery and changed bytes. `resumable_upload_reports_have_acks_and_path` checks replay at three
  offsets, ID reuse with another name, and replacement of the published inode.
- Legacy development receipts without a content digest, and partial authoritative
  receipts from the earlier writer, fail closed without changing the receipt or
  published file. They are not migrated from the current file's bytes. A phone
  encountering one must start a new upload ID; retrying that old ID remains an
  error. `upload_completion_refuses_legacy_hashless_and_partial_receipts` checks
  this policy with and without a supplied digest.
- **Regression detectors:** `another_phone_cannot_resume_an_earlier_upload_part`,
  `resumable_upload_reopens_from_the_last_ack`,
  `resumable_upload_root_alias_does_not_clean_workspace_parent`, and the
  `upload_parts_*` unit tests cover isolation, redial, confinement and permissions.
- **Open:** there is no total quota per phone, and old uploads are not
  cleaned up. Both are bounded only by the person's disk.

## `auth`: pairing a phone with this Mac

When the app supervises hostd, every link starts with `auth`. A channel the
phone opens after `auth` waits for its outcome (at most the signature and
approval waits) and is refused with `unpaired` unless it pairs; a channel with
no `auth` before it (`echo` included) is refused at once. The design is in
`verify/phone-approvals.md`.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | No. Its arguments are two P-256 public keys, a display name and `pair` or `unpair`. It runs nothing and reads no file. |
| Mutates or destroys objects the session does not own? | It can only ask the person to approve this link's own device id (stamped by the backend, never taken from the arguments), or, with `unpair` and a signature by the approved identity key, ask the app to forget that same device. |
| Reads local state the remote should not see? | It answers only a fresh 32-byte challenge and the Mac's own device id. The paired list stays in the app (a 0600 file per signed-in user). |

- **Prompt limits.** A token holder can bring any number of fresh key pairs,
  so the deny list (keyed on the key) alone does not stop it re-asking. hostd
  runs one `auth` at a time per link (`busy`), lets at most 32 channels wait
  behind it (`busy`), and asks at most 3 new identity keys per device id and
  6 in all per 10 minutes. After the person refuses a key, that device id
  asks nothing for 10 minutes whatever key it brings (`rate_limited`). hostd
  asks nothing until the app sent its approved list, so an approved phone is
  never asked again after a hostd restart.
- **What the phone sends before its own check.** To save round trips on a
  reconnect, the phone opens `acpmux` right behind `auth` and sends acpmux's
  `initialize` (protocol version, client name) and the first page's watch
  (`enabled`, a row limit) before it has checked the Mac's proof. Neither
  carries a secret, a session id or content. A real Mac holds both until
  `auth` passes; the phone applies no reply and no notification until its own
  check of the Mac passed, and closes the channel when it fails, so a Mac that
  cannot prove its pinned key learns only that a cmux phone asked for its
  chat list (ask-48f698fc26). Until then the phone keeps at most 256
  notifications, 8 MiB of them in all, from that channel (`AcpmuxConnection`
  `held`). One rule bounds every message while its frames arrive, plain or
  compressed (`MessageJoiner` `budget`): it may grow to at most what is left of
  the 8 MiB, a compressed one judged by its header before it is inflated. The
  one exception is decided from the message's first bytes (`{"id":N` or
  `{"jsonrpc":"2.0","id":N` in the first 64 bytes of text, with at most 4 KiB
  of compressed bytes inflated to read them): an answer to one of the phone's
  own two requests still waiting may be 64 MiB as on any connection, once per
  request, so an older Mac that ignores the row limit still delivers its whole
  list. A Mac that sends more is cut off while it sends (the channel closes;
  nothing is dropped quietly), so one that never passes the check holds at most
  8 MiB of notifications and two answers of 64 MiB, what an honest Mac's
  answers may take, in the phone's memory while it waits.
- **Prompt content.** `pair_request` carries `registered_at_ms` (PROTOCOL.md
  "Pairing"): when the backend first saw that device id. The phone sets the
  `name` it shows, so a spoofed "Aziz's iPhone" from a device registered
  minutes ago is visible as new.
- **Rule 6 (tests):** `pairing::tests` and the pairing cases in
  `tests/host.rs` (a token alone reaches no service, a forged signature asks
  nobody, approval opens the link, a new approval key asks again, unpair
  reaches the app, a refused key is closed `denied`, channels opened
  behind `auth` wait for it, one `auth` per link, a refusal silences new keys
  from that device id, and nothing is asked before the app's list arrives).

## `pair-requests`: another paired device answers a waiting pairing

Leo, 2026-11-22: "ok surely we dont need to be bottled this hard by a click. and esp on a single
machine." A probe phone of the person's own account should pair without a gesture on the Mac. The
person's devices that this Mac already paired can now answer it (`src/pair_requests.rs`):

- `{"action":"list"}` returns the requests hostd holds open in `auth` now (id, name, kind, the
  16-hex fingerprint of the approval key, or the identity key for a machine, and how long each has
  waited). `{"action":"answer","deviceId","fingerprint","allow"}` answers one.
- **Same account only.** The link reaches hostd only through the team hub's admission
  (`host::admitted`: `fromUserId` is the Mac's own user), so a device of another account never gets
  a link to open it on, and a probe of another account never reaches `auth` to wait.
- **Only a device already paired with this Mac.** The service sits behind the pairing gate like
  every other: a Stack token alone (audit B2) or a device still waiting opens nothing (`unpaired`).
  A machine needs the Control grant (`peer::need_for`). A device never answers its own request
  (`forbidden`).
- **Named, not guessed.** The answer names the device id and at least 8 hex of the fingerprint
  the Mac's prompt shows (`fingerprint_mismatch` otherwise), and only a request hostd waits on now
  can be answered: with none, `no_waiting_request`. Other keys under the same id are another request.
- **The app still decides.** hostd emits `pair_answer` with the keys; the app answers only its own
  waiting prompt with the same keys, only while the answering device is still on its paired list,
  through the same path as the person's Allow or Don't Allow (`IPhoneHostService.answerFromPairedDevice`).
  The answer is recorded in Activity.
- Not changed: the first device of an account still needs the Mac's Allow (or a pairing code),
  and nothing approves with account credentials alone.

Tests: `pair_requests::tests` (paired device approves, unpaired refused, nothing waiting, other keys
and self answers, deny forwarded, machines named by identity key, Control needed) and
`tests/host.rs` `a_paired_device_of_the_same_account_approves_a_waiting_request` (end to end over a
link, including another account's dial refused).

## Parity round 2: Codex, model proxies, Restart Shell, the Mac's last pick (`feat-cnx-ios-parity2`)

### `acpmux`: Codex from a phone

- **What changed.** acpmux bridges Codex through `codex app-server`
  (`codex_app_server.rs`) and lets an authenticated remote (Web) connection
  pick any bridge mode (`any_mode_for_web`, Lawrence 2026-10-13). A session a
  Web client *starts* begins in the bridge's `ask` mode
  (`web_modes::BRIDGE_ASKING_MODES`; cmux-codex-acp c30e6489: approval policy
  `untrusted`, workspace-write sandbox), also as a new handoff target.
- **The owner's phone** (T45). With Full access on, it starts and switches
  Codex chats in any mode, full access included, and starts the codex-acp
  adapter, as the Mac app does; hostd forwards `session/set_mode` and
  `session/set_config_option` as is (the phone-mode filter in
  `acpmux_policy.rs` is gone). With Full access off, the Web rules above
  apply. Test: acpmux `a_remote_device_starts_the_codex_bridge_in_its_asking_mode`
  (a Web client).
- **Rule 2.** No new method.

### `acpmux`: a remote chain reaches its own model proxy (and nothing else)

- The remote-chain Seatbelt profile opened the port of the `ANTHROPIC_BASE_URL`
  in the profile's env, but Claude Code applies its user settings `env` over its
  process env, so it used another endpoint (EPERM or a hang). Now the endpoint is
  the one Claude uses (profile or route, else the user settings env, else the
  login env); only its port opens (loopback only when the endpoint is loopback);
  the inline `--settings` pins it (no project file can move it); and a profile's
  own route skips the user settings source (`--setting-sources project,local`),
  whose env would replace the route's key. No new hole: one port, as before.
- `sr claude proxy` (`claude-sr`) would start a loopback listener, which the
  sandbox forbids; a remote chain runs Claude Code itself to the subrouter server
  (`SUBROUTER_URL` or sr's default server), with the same placeholder token the
  launcher fallback uses (the server ignores it). Refused when no server is set
  or the profile carries other `sr` options.
- Tests: `endpoint_tests` (order, pin, setting sources, one loopback port, sr)
  and, on macOS, `a_remote_chain_reaches_its_own_loopback_model_proxy_and_nothing_else`.
- A chat the owner's phone starts with Full access on is not a remote chain (T45):
  it runs as one the Mac app starts, without this sandbox. Chats a Web client
  starts (Full access off, the dashboard token, a browser) still are.

### `daemon`: Restart Shell Here (`restart-tab`)

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | It starts the dead terminal tab's own recorded launch again (the person's shell, or the program the Mac started there), on this Mac, under the same terminal id, with the fields the Mac's button sends. The daemon refuses a live tab (`tab-not-dead`) and a non-terminal (`tab-not-terminal`). |
| Mutates or destroys objects the session does not own? | Only the person's own tab, as the Mac's button does. |
| Reads local state the remote should not see? | No. |

- **Rule 4 (live verification), 2026-10-15.** Rig Mac `cmux-mobile-p2-1585ab34` (a real
  build of this branch on mini-cmux11s). The tab's terminal host was killed until
  the Mac stopped respawning it (the tab dead, `restart_exhausted`); the phone's
  Restart Shell Here sent `restart-tab {surface}`; the Mac listed the same tab live
  with a new shell, pid 55788, whose parent was the rig app's own
  `cmux-tui __terminal-host --owner com.cmuxterm.app.debug.cmuxMobile.p2.1585ab34`, i.e. it ran
  on the Mac under the person's daemon, and a command typed from the phone ran
  there (`verify/parity-mac.md` Round 2, `restart-shell.mp4`).

### `acpmux`: the Mac's last New Tab pick (`_acpmux/new_chat_picks_set`)

- Set only by the person's app on its proven person connection (memory only),
  while iPhone connections are allowed for a signed-in account; shown in
  `_acpmux/harnesses` as `lastPicks`. Short identifiers and absolute folders only.
- Cleared (an empty set, sent once) when iPhone connections turn off, the account
  signs out, or nothing is picked.
- Rule 2: it runs nothing and changes no session; a phone reads agent and model
  ids and the folders the person picked them in on this Mac (up to 50, any folder
  a New Tab chat was started in, not only open workspace folders). Tests: acpmux `the_apps_last_new_chat_picks_reach_a_remote_device`,
  CmuxNext `NewChatPicksTests`.

## Parity round 3 (`feat-cnx-ios-parity3`)

### `daemon`: Reopen Saved Tab Group (`reopen-saved-tab-group`, `delete-saved-tab-group`)

The phone sends what the Mac's own palette rows send:

- `reopen-saved-tab-group {saved, pane, transaction?}`
- `delete-saved-tab-group {saved}`
- `list-saved-tab-groups`

hostd forwards them with every field the daemon takes (T45).

What the daemon does (cmux-tui `mux/tab_groups/reopen_saved.rs`,
`reopen_saved_tab_group_as`):

- It looks the record up by id in this daemon's own presentation state
  (`presentation_snapshot().saved_tab_groups`). The saved groups are personal
  state of this Mac's home session (`SavedTabGroupRecord`, one room each); a
  phone cannot name a record of another Mac or person, and an unknown id is
  `not found`. A group that is already open is returned unchanged (no spawn).
- A terminal member whose saved terminal still runs is reattached (a new view of
  the same terminal). Otherwise it calls `new_tab_as(actor, pane, cwd, None)`:
  the person's login shell, no command and no environment, in the folder the
  record holds, on this Mac's terminal host, as New Terminal does. The record
  holds only `terminal_id`, `cwd` and `title` for a terminal
  (`SavedTabMember::Terminal`); it has no command field, so nothing but a shell
  can start.
- A browser member reopens its saved page (`new_browser_tab_as` or the frontend
  browser record with its saved engine and profile).
- Records are written only from a live group by `save-tab-group`
  (`saved_record_for`: the members' presented folder and page). The phone can
  pin a group of its own tabs; the folder of a terminal it reopens is a folder that
  terminal was in, which the phone could already reach by typing `cd`.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | It starts the person's login shell (no command, no env) in each saved terminal's folder, and reopens saved pages, on this Mac, as the Mac's palette does. |
| Mutates or destroys objects the session does not own? | Only this daemon's saved records and panes, the person's own. Delete removes the record; an open group stays, unlinked, as on the Mac. |
| Reads local state the remote should not see? | `list-saved-tab-groups` returns the saved groups' names, colors, folders and page URLs: the same folders and pages the phone already reads for the open tabs (`list-workspaces`). |

- A browser member may be a page of any scheme (a page the person had open on
  the Mac); a reopen restores the page the person saved.
- Tests: phone CmuxMobileLive `SavedTabGroupTests`, CmuxMobileWorkspaces
  `savedTabGroupsFromThePageMenu`.
- **Live check: passed (round 3, 2026-10-15, rig `cmux-mobile-p3-153f3482` on mini-cmux11s).** A
  saved red group of two terminals (one `cd`'d to `/tmp/p3saved-check`) was closed with
  `end_terminals` (old shells 25525, 25558). From the phone, page menu > Reopen Saved Tab
  Group… > P3SAVED: the Mac listed both tabs again in 0.2 s, each a NEW `/bin/zsh` (28056,
  28066) whose parent is the rig app's own `cmux-tui __terminal-host --owner
  com.cmuxterm.app.debug.cmuxMobile.p3.153f3482`, with working folders
  `~/cmux-next-ios-e2e/p3/proj` and `/private/tmp/p3saved-check` (the saved ones, `lsof`). Delete
  Saved Tab Group… removed the record in 0.2 s; the open group stayed. Video
  `~/cmux-next-ios-e2e/p3-raw/reopen-saved-group.mp4`.

### `daemon`: Duplicate Workspace

The Mac duplicates a workspace in the app (`WorkspaceBlueprintBuilder`: `new-tab {cwd}`
per terminal). No daemon command does it, so the phone composes the copy from daemon lines:
`new-workspace {name}`, `new-tab {pane}` (hostd adds the pane's folder, as for New
Terminal), `new-browser-tab {url, pane}` and `send` of `cd '<folder>' && clear` into each new
shell. A folder that the line editor could act on is never typed
(`WorkspaceFolderPath.isTypable`, shell safety). Tests: CmuxMobileLive `duplicatePlanFollowsTheTabs`,
CmuxMobileWorkspaces `duplicateWorkspace`.

### `acpmux`: opencode from a phone

Superseded 2026-12-05 for a paired phone: it is served as the Mac's own pane, which starts
opencode (see the top of this file). The analysis below still holds for a Web client.

opencode v1.19.0 cannot be forced to ask from outside. Its own config sources (global, org,
managed, MDM, agent files) merge after anything a launcher sets, or are appended after it,
and rules match last-wins (details and source paths in `verify/parity-mac.md` round 3 and
`web_modes::REFUSED_FAMILIES`). So a Web client, which must stay in a mode that asks, cannot
start it ("opencode's own settings on this Mac can let it edit and run commands without
asking"). The owner's phone with Full access on starts it as the Mac app does (T45).

## Test-only pairing seed (DEBUG builds)

A hidden rig app cannot press the person-only "Allow … to connect?" prompt.
For tagged test instances only, a DEBUG build reads `CMUX_NEXT_IPHONE_PAIRING_SEED`
once at launch: the path of a JSON file `{"devices": [{"id"?, "name"?,
"identityKey"?, "approvalKey"?}]}`. When a phone asks, the app reads that file;
an entry whose given fields all match the request (at least an `id` or a `name`)
pairs it without the prompt, exactly as Allow would (`IPhonePairingSeed`). A
Release build compiles none of it and ignores the variable, so it is no path
for anyone but a developer who launches their own DEBUG build with it. The e2e
rig sets it in the rig app's `LSEnvironment` (`e2e/mac.py`) and names its
simulator; it never clicks Allow and never writes `paired-devices.json`.

## A delivered session in simulator builds (`CMUX_MOBILE_STACK_REFRESH_TOKEN`)

A fleet step's own session (hq build-fleet `sign_in`, `scripts/lib/fleet-signin-session.sh`) reaches
the app as `CMUX_MOBILE_STACK_REFRESH_TOKEN` in one `simctl launch` environment.
`CmuxMobileAuthModel.launchTokenStore` adopts it, while the app's own store holds no session, in DEBUG
builds and in a simulator build of any configuration, so a probe can sign in a Production simulator
build. The gate is compile time (`#if DEBUG || targetEnvironment(simulator)`): no device binary
(TestFlight, App Store, a signed development install) contains the read. The build's Stack project
is unchanged, so a Production build takes only a production session. The token goes only to the
app's keychain store, is never logged and never in argv, and becomes the app's own session, which
a sign-out revokes. Whoever can set a simulator app's launch environment already owns its container
and keychain, so this gives them nothing new.

## Dev auto-approve (DEBUG tagged dev builds)

A tagged dev Mac pairs its own tag's iPhone app without the person-only "Allow “<phone>” to
connect?" prompt, exactly as Allow would (`IPhoneDevAutoApprove`,
`IPhoneHostService+Pairing.swift`). It applies only when all of these hold:

- the Mac app is a DEBUG binary (`#if DEBUG`; a Release build compiles none of it) whose bundle id
  is `com.cmuxterm.app.debug.<tag>` and which ships a tag (`BuildIdentity`, from the bundle's
  `LSEnvironment` `CMUX_TAG`, never the process environment). NIGHTLY, RC, staging, release and
  untagged DEV bundle ids never auto-approve;
- the request is a phone, never a machine (`kind` `mac`/`linux` always asks);
- the paired list it would join is the signed-in user's (`account.userID == list.userID`), and the
  Mac was not removed from the account. Admission is already same-user only (hostd serves a dial
  only when the backend stamped it with the Mac's own user, "Who the peer is");
- the phone names the same tag in its `auth` argument `bundleId`. hostd forwards the value as
  `bundle_id` (PROTOCOL.md “Pairing”). iOS sends `dev.cmux.mobile.<tag>`. A tagged Android DEBUG
  build sends its installed package `dev.cmux.android.t<tag>` with dashes encoded as underscores.
  The host accepts the canonical lowercase Android format and checks the decoded tag. Untagged and
  release Android apps omit this argument. Malformed and reserved Android tags cannot auto-approve.
- the launch did not set `CMUX_NEXT_IPHONE_APPROVE_FIRST=1` (`review.sh --approve-first`), which
  keeps the prompt to test it.

The bundle id is the phone's claim, not a proof. The safety argument is the conjunction, not the
claim: only a developer's own DEBUG build runs this code, and only a device that already signs in
as that developer reaches it, so the most a false claim gains is what the developer's own phone
would get by pressing Allow on their own dev build. The tag check keeps a dev build from adopting
the developer's other phones and apps (the App Store app, another tag's build) by accident. It
writes the same paired-list entry Allow writes; the phone's keys, signed approvals and Settings >
Mobile removal work as for any paired phone. Recommendation filed on #13742.

Its other half holds in every build and only removes prompts: a request from a dev iPhone app
(`dev.cmux.mobile.<tag>`) to any Mac but its own tag's dev build (NIGHTLY, release, another tag)
shows no prompt, banner or Dock bounce, except an app with no build space (cmux Dev
`dev.cmux.mobile.dev`, Production `.prod`, Demo `.demo`) on a NIGHTLY, RC or release Mac, which is
that app's own Mac and shows the usual "Allow … to connect?" prompt (2026-11-28: cmux Dev only waited
quietly on the person's NIGHTLY, so it never connected). A quiet request waits in Settings > Mobile, where the person can still
allow it. Quiet requests have their own few places (`MobileHostPairPrompts.quietLimit`, the oldest
going first) and never take one of the places that cap real prompts, so dev phones can never block
the next real phone's prompt. A signed-in phone dials the Macs it lists, which can be another build on the same
computer, and that prompt was one the person never meant to answer (2026-11-17: an `ios-onboard`
phone asked a running `cu-all` build, which had no code and prompted). A false claim here gains
nothing: it only hides a request from the prompt. The person's own Approve Phone Requests
Automatically (`mobile.autoApprovePhones`) never pairs such a request either: with the setting on,
another build's dev iPhone app still waits quietly, so only the person's Allow in Settings > Mobile
pairs it there (route audit, 2026-11-24). Every other phone of the account, the App Store and
TestFlight apps included, pairs with the setting on as before, and so do the iPhone apps with no build
space on a NIGHTLY, RC or release Mac: the Production configuration (`dev.cmux.mobile.prod`), the shared
Demo build (`dev.cmux.mobile.demo`) and cmux Dev (`dev.cmux.mobile.dev`), whose Mac that is. Their names
are reserved tags, so no tagged dev build has them.

## End-of-task hand-off: pairing through dev auto-approve, and a readiness receipt (DEBUG builds)

`scripts/review.sh` pairs each phone with the same-tag Mac without anyone at the Mac, and changes
no trust rule to do it. The Mac's pairing code (a QR with a single-use pre-approval) is retired
(2026-11-20): the phone, signed in to the Mac's account, asks as every phone does, and the tagged
Mac's DEBUG dev auto-approve (above) allows its own tag's phone. The hand-off reads the tagged Mac's
iPhone-host device id from the Settings page's `iphone` card (`cmux.settings.host.lists` over the
tag's own control socket) and names it in the phone's DEBUG launch environment
(`CMUX_MOBILE_FOCUS_MAC`), which only makes that build the team's picked Mac, as a tap in the Macs
list does; it carries no secret and grants nothing. hostd still refuses a phone of another
account. It sets no pairing seed, presses no Allow, writes no pairing state and turns no setting on.

A DEBUG launch with `CMUX_DOGFOOD_READINESS_NONCE` writes
`Library/Application Support/cmux-dogfood/readiness.json` in the app's own container
(`DogfoodReadiness.swift`): the launch's nonce, the account's email and user id, how the session
started, and the focused Mac's device id, name and whether its link is paired and connected. No
token, password or key; the checker refuses a receipt with a secret-like field. Release builds
compile none of it. A launch that resolves signed out writes a signed-out receipt (no account, no
Mac), which `--no-auth` uses; that mode's session clear is the existing DEBUG-only
`CMUX_MOBILE_CLEAR_AUTH=1` (`CmuxMobileAuthModel.live` reads it only when `DEBUG`), so no clear path
ships. `--manual-pairing` names no Mac to the phone.

## A tag's own Cloud backend (`review.sh --backend`, DEBUG builds)

The hand-off can point a tag's Mac and phone builds at that tag's own backend stack on the dev VM
(`scripts/cmux-next/cloud-dev-stack.sh`) instead of the shared dev Workers. Both apps then send the signed-in account's bearer
token to that origin, so the origin is allowlisted in each app, not only in the script:

- **Allowed:** the shared development deployment (`dev`, its API origin, `preview-N`), one machine
  of the team's tailnet, `https://<machine>.tail137216.ts.net[:port]`, and one public slot's API host,
  `https://api.s<N>.wdev.cmux.dev` (N is 1-3 digits; no port). All HTTPS only, with no path, user,
  query or IP. Anything else is refused and changes nothing: iOS `CloudBackendOverride`, Rust
  `cmux-cloud-environment` and `review_mac.py backend-check` hold the same three patterns.
  - Another tailnet's `*.ts.net` name is refused. A Tailscale Funnel name is public, so before this
    rule any Funnel host could be named.
  - Under `cmux.dev`, only a slot's `api.` host is a backend. Its `mobile.` and `hub.` siblings are
    reached only through that API's client-config.
  - The allowlist limits what a DEBUG build can be pointed at by someone who can already set its launch
    environment or write its files. Shipped builds never take a tailnet or public stack origin from any
    source.
- **Public origin (a phone off the tailnet):** the same stack also answers on `api.`, `mobile.` and
  `hub.` hosts of its slot under `wdev.cmux.dev`. The Worker `cmux-wdev-gateway`
  (`scripts/cmux-next/cloud-dev-stack/gateway`) serves those hosts.
  - **What it admits.** The gateway refuses every request that does not carry a credential it verified
    itself, before the stack's unmerged code runs. It accepts:
    - a Stack Auth access token of the development project, signed by the project's key, unexpired, not
      anonymous or restricted, with a verified email in a cmux team domain (`manaflow.ai`); or
    - a token that stack signed of a kind that stands for a signed-in account: the API's access tokens
      (`aud` `api`), the hub's sessions (`iss` `device-hub`) and its tickets (`typ` `dh-ticket`),
      checked against that stack's public keys. The stack issues these only to an account the gateway
      admitted. Every other token it signs (OAuth state, model gateway run tokens, free inference) is
      refused, though its signature is the stack's.

    The only open paths carry no data: `GET /v1/health`, and the API's `GET /v1/client-config` and
    `/.well-known/jwks.json`. Anyone can send them, so on a public host they never wake a stopped stack
    or count as its activity; only a request that passed the gateway's check does. A token under a key
    the gateway has not cached refetches the key set at most once a minute.
  - **The path to the VM.** The gateway reaches the VM through a Workers VPC service and the Cloudflare
    Tunnel `cmux-wdev` (`cloudflared` on the VM, `cmux-wdev-tunnel.service`), which ends at the VM's
    router on 127.0.0.1. The tunnel has no public hostname or ingress rule, so the gateway is the only
    way in from the internet; a request to the tunnel by any other route gets 503. Within the Cloudflare
    account, another Worker could bind the same VPC service; account access is already a higher trust
    level than a tag stack's data.
  - **Slot reuse.** The router serves a public host only for the stack that holds that slot. It refuses
    a request whose `X-Cmux-Build-Space` names another tag, without naming either tag: for example, a
    phone that kept a released stack's origin after the slot went to another tag.
  - **What's left.** Anyone with a cmux team account can reach any slot's stack, the same as any tailnet
    member can reach any stack today. The tunnel token lives only on the VM
    (`<base>/secrets/tunnel.token`, mode 0600). The tunnel must have no private-network routes, so a
    WARP client in the account cannot reach the router directly. The stack's JWKS key id contains its
    tag, so `/.well-known/jwks.json` names the tag.
  - **Team keys on the VM.** Two team credentials reach every stack's Workers, so a stack's unmerged code
    can use them, as the hq classic per-tag stacks on the same VM already can:
    - the Cloudflare TURN key (1Password "Cloudflare TURN Server API Key"), from which each stack's
      mobile Worker mints the 1 h TURN credentials of `/v1/ice`, as the shared dev Worker does. An up
      sends it with `op` over SSH stdin to `<base>/secrets/turn.json` (mode 0600). It is sent only when
      the VM has none or Cloudflare refuses that copy, and it is never printed.
    - the development Stack project's server key, which the stack's API needs to read a person's teams
      from Stack. The VM's classic dev backend already keeps it (`/srv/cmux-dev/secrets/runtime.json`),
      and a stack reads it there only when it names the API's own development project.

    Each reaches its Worker only through a mode-0600 `.dev.vars`, and log tails that a refused start
    or wake prints have both values removed.
- **Phone:** read only in DEBUG builds (Debug, Demo): `ChiefCloudConfig.current` compiles the read
  out of Release, TestFlight and App Store builds, and Production removes the kept value at launch
  (`DeveloperOptions.storedKeys`). The first hand-off launch passes `CMUX_NEXT_CLOUD_BACKEND`; the app
  keeps it in its own defaults for later launches, and an empty value clears it.
- **Mac:** read only by DEV bundles (`com.cmuxterm.app.debug[.<tag>]`), from the launch or the tag's
  `backend.json`; NIGHTLY, RC and Release ignore the file and refuse a tailnet or public stack origin.
  A tailnet backend's client-config may name only its own host for other services, and a public one
  only its own slot's `mobile.` and `hub.` hosts. No other backend's client-config may name a tailnet
  host or a slot's host. Each override has its own sign-in storage, so no other backend's session
  is sent there.
- **Visible:** Settings > Developer > Cloud backend (phone), Settings > Accounts (Mac), the DEBUG
  readiness receipt's `cloud_backend` and the Mac's `auth.status`; the hand-off checks both apps
  report the asked-for origin.

## The performance dashboard (DEBUG and Demo builds, `aziz/ios-ws-list-perf`)

Settings > Developer > Performance can serve a live dashboard of the app's own measurements to a
browser on the person's Mac (`PerfServer`, port 17355 to 17359). It is the app's one listener that is not
bound to loopback, so its bounds are written here.

- **Who can reach it.** It is compiled only into DEBUG and Demo builds, and listens only while the
  person has turned the Performance Monitor on (off by default, `devswitch.perf.monitor`) and the app
  is in front. A peer whose address is not private (loopback, link-local, RFC 1918, 100.64.0.0/10,
  fc00::/7, fe80::/10) is closed before a byte is read, and it never listens on the cellular
  interface. It advertises nothing (no Bonjour): the person reads the address off the Settings page.
  A first bind never asks for address reuse, so no other app can share the port; a rebind of the
  port it listened on in the last minute (the app came back from the background) asks for reuse,
  as the loopback listeners above do, so the dashboard keeps its address.
- **Which requests it takes.** The `Host` must name the phone by an address, `localhost`, a
  one-word name, a `.local` name or a tailnet's `.ts.net` name: a DNS-rebinding page names its own
  site and is refused, so a page of another site can neither read the numbers nor start the bench.
- **What it answers.** GET: the monitor's numbers (CPU, memory, frames, stalls, the Workspaces
  list's counts and layout shifts), the phone's model, iOS version and the build's bundle id and
  version, the stress bench's runs, and, for a main thread held 12 ms or more, the names of the
  functions it was running (the app's and the system's code symbols, or a system library's name
  and a place in it, never an argument or a value), with those holds added up by the app's
  innermost function on the stack. No workspace, title, chat, path, account or token: an event's detail names a row only
  when it is one of the bench's own fake rows.
- **What it does.** POST starts or stops the Workspaces stress bench, which lists a fake Mac's rows
  in the app and sends nothing to a real Mac. A POST needs the `X-Cmux-Perf` header: a page of
  another site cannot send it without a CORS preflight, and the server answers no preflight. A POST
  that carries an `Origin` other than the server's own is refused too.
- **Limits.** A request is at most 16 KiB and one connection answers one request, with no body
  read. There is no authentication beyond the above: anyone on the same private network can read
  the numbers and start the bench while the monitor is on. That is the reason it is off by default
  and absent from Release, TestFlight and App Store builds.
- **Share Recording.** The same page's Share Recording row hands the monitor's measurements (what
  `/api/samples` answers: samples, events and the causes of main-thread holds, each a stack of
  function names) to the system's share sheet as a JSON file, written to the app's temporary
  folder when the person shares it. It goes where the person sends it and nowhere else; nothing
  is uploaded. It holds no message text, no account and no token: the numbers and the names of
  functions only, as the dashboard shows them.

## Notification replies: the mailbox, sealed pushes and terminal input (`feat-cmux-next-ios-push-fallback`)

A reply from a notification reaches the Mac over the link, or through the
mailbox when the link is down, and is applied as the same request from the
phone would be (T45: no phone-only reply rules). Wire format: PROTOCOL.md
"Sealed pushes and the reply mailbox".

| Threat | What stops it | What's left |
| --- | --- | --- |
| The Worker (or someone holding a stolen Stack token) forges a reply | the Mac opens only what is sealed to its box key and signed by a paired phone's identity key (Secure Enclave); the Worker-stamped sender must be that phone | none: a token alone signs nothing |
| A replayed, late or re-issued reply | one-time id and nonce, kept on disk with each id's outcome until expiry (an unreadable store applies nothing); `expiresAt` at most 600 s after `issuedAt` and 660 s after the Mac's clock; the phone's window is 540 s from when the person made it and a Retry keeps it; an Allow also spends acpmux's own decision nonce | none beyond the window |
| A reply applied twice (link and mailbox, or a lost ack) | the link's `reply_id` and the mailbox id share one spent store; a repeat answers the first outcome; a text prompt carries one `promptId` with `resend: true` on both paths, which acpmux runs once, also across a restart | none |
| A reply applied to something else | it names one session, permission, conversation or terminal notification, and hostd checks it is still pending; an Allow is bound by the acpmux approval signature to that prompt, option and daemon run; a Deny with no option takes only a reject | none |
| The Worker claims a reply was applied | every outcome is signed by the Mac identity key; the phone takes it only with a signature that checks against its pin, else says "Not confirmed" | none |
| A removed or refused phone | the Mac checks its current paired list and denied list on every reply | a removal not yet on the Mac (the Mac app was off) applies when it next starts |
| The Worker or APNs reads notification content | sealed pushes (ECIES to the phone's push key, signed by the Mac identity key); the generic banner names only the Mac; when every paired phone has a key the content never leaves in clear, also when one box failed | phones without a push key (older apps) get plain content; kinds, ids, sizes, timing and the target Mac stay visible |
| A forged push steers an answer (fake question, swapped labels, fake terminal Reply) | the phone acts on no unsealed push from a Mac that seals to it; a sealed push is opened again from its box before a button acts; answers are bound to the live option's label | before the first pairing with that Mac (trust on first use) |
| A genuine sealed push replayed under the service's own banner and category (no `mutable-content`, so the service extension never ran) | a sealed box acts only when the banner, subtitle, body and category shown are what the phone writes from that box (`PushTrustGate.Shown`); otherwise a tap only opens the app | none |
| A replayed old push | `postedAt` in the box; past 15 minutes its buttons stop acting | none |
| A changed box key in the shared keychain | the box key's signature is checked against the app's own pin before each reply is sealed | none |
| Input into a terminal from a notification | the Reply action is `authenticationRequired` (device unlock, the iPhone's protection of its owner) and offered only when the poster asked for replies; the Mac requires `reply: true`, a row at most 15 minutes old, and that the posting process (pid and executable, recorded at post time) still holds the terminal, as for a reply to the Mac's own banner; on a terminal where an agent runs, one write bound to that agent's session, made only while it waits at its prompt (`send-expect-agent-v1`) | a program's notification can invite a harmful reply: the person reads what they send |
| Queue flooding | 32 pending per Mac, 60 posts a minute per user, 10-minute expiry | a token holder can delay real replies for up to 10 minutes |
| A lost, unlocked phone | the same as the app itself; removing the phone from the Mac (or the account) ends its replies | none new |

Policy: `notification-reply` passes on the `daemon` lane as for the Mac app;
hostd's mailbox applies a reply as the same link request. The mailbox's own
bounds (4 KiB of text, a 16 KiB sealed box) are the service's frame size.
A machine peer's `notification-reply` keeps the pre-T45 check (one
notification, 1 to 4 KiB of text; `machine_policy.rs`).

## Starting cmux from a phone (`mac-standby-v1`, 2026-12-04; on by default since T45)

A paired phone can start cmux on a Mac where it is not running (PROTOCOL.md "Starting cmux from a
phone"). Settings > Mobile > Let Your Phone Start cmux (`mobile.startFromPhone`) is on by default
since T45 (it was off when Aziz, iOS owner, decided the feature on 2026-12-04); an off the person
set on the Mac (`cmux-next.json`) or MDM set is kept. Only a phone the person approved on the Mac
can use it. On, with Allow iPhone Connections and a signed-in account, the app
registers its login item (below).

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | One fixed thing: it opens this Mac's own cmux app (the path hostd wrote, the app hostd runs from) in the background, hidden, never activated. No argument, URL, file or environment from the phone reaches it. Nothing runs when cmux already runs. |
| Mutates or destroys objects the session does not own? | No. Once cmux runs, the phone links to it as before: pairing, the Mac identity pin and every service's policy apply unchanged. |
| Reads local state the remote should not see? | No. The phone learns only `starting`, `running`, `refused` and a fixed reason word. |

What each credential can do:

- **The helper holds no account credential.** It never sees the Stack refresh or access token, the
  Mac identity key, a phone credential or the paired approval keys. It holds the **standby key**
  (`standby-key`, 0600), which the service accepts only to open this one Mac's standby socket. With
  it a holder can: show this Mac as `standby` to its owner's phones, and receive the owner's wake
  requests for it (which phone asked, when). It cannot register a device, sign in, list devices,
  open a signaling socket, take part in a dial, read the mailbox, send a push or touch another Mac.
- **A stolen standby key** (someone who copied the file): the person's phones may show Start cmux
  for this Mac while the thief holds the socket, and the thief learns when the person asks to start
  it. Turning the setting off, signing out, turning iPhone connections off or removing the Mac
  deletes the key on the service and closes that socket. No link to this Mac follows from it: links
  need hostd's Stack token and the Mac identity key the phones pinned.
- **A stolen Stack token** (or the service itself) can send wake requests, but cannot sign one: the
  helper accepts only a signature by the identity key of a phone this Mac paired (Secure Enclave on
  the phone). The worst a forged request does is nothing (`refused`).
- **A malicious or lost paired phone** can start cmux on its owner's Mac, at most once per 20 s and
  12 times an hour, hidden and unfocused: no window comes forward and nothing types. Removing the
  phone (Settings > Mobile) takes it out of `standby.json` at once while cmux runs (the next
  `devices` line), and turning the setting off stops all of it.
- **Replays**: each request names this Mac and the phone, is valid for 120 s and its nonce once; a
  captured request cannot start cmux again or start another Mac.

What the Mac checks before it opens cmux, in order: the setting is on (`standby.json` exists; off
removes it and unregisters the helper), the phone is one this Mac paired, the signature verifies
with that phone's identity key, the request is fresh and unused, the rate limits, the app path
exists, and cmux is not already running.

What is logged: every judged wake is a line in `wakes.jsonl` (time, phone id and name, result,
reason), and the Mac's Settings > Mobile shows the newest ("Started by Aziz's iPhone at 10:02").
The service logs nothing new beyond its usual request lines.

How the person turns it off: Settings > Mobile > Let Your Phone Start cmux, or
`cmux settings set mobile.startFromPhone false`; turning iPhone connections off or signing out
also stops it. macOS lists the helper in System Settings > General > Login Items, where it can
be turned off as well (the app then shows that it needs allowing).

Not covered: a Mac that is asleep. Nothing on the internet reaches a sleeping Mac's processes, so
no phone can wake it; "Wake for network access" wakes it only for devices on its own network
through a Bonjour Sleep Proxy, which this link does not use. The Mac keeps itself awake instead
(`phone.keepAwake`, and `phone.keepAwakeWhileConnected`, off by default: also on battery while a
phone is connected). Before login after a restart nothing of the person's runs (FileVault), so
the helper comes back only at login.

## Why a Mac is offline (`going_offline`, 2026-12-04): no trust change

The Mac says on its own signaling socket why it goes offline (`quit`,
`sleep`, `connections_off`, `signed_out`; PROTOCOL.md "Why a Mac is
offline"), and the user's phones list it. This opens no path to the Mac and
changes no policy:

- It is service metadata, not a link service: no phone reaches anything on
  the Mac with it, and hostd accepts nothing new from a phone.
- Only a Mac's own socket may say it (a phone's is refused), and the hub
  keeps it in that Mac's row of the user's own hub, the same place as
  `online` and `lastSeenAt`. Only that user's own sockets and routes list it;
  teammates never see each other's Macs (0.10.0), so nobody else learns when
  this Mac sleeps or quits.
- The hub keeps only one of four fixed words and the time; anything else is
  kept as nothing, so no text from a Mac reaches a phone through it.
- A Mac that does not say why (a crash, a lost network, an older build) is
  listed as before. Nothing is inferred: phones say "asleep" only when the
  Mac said so.
- No power default changes: nothing over the internet wakes a sleeping Mac.
  `KeepAwakeService` holds idle sleep off only while connections are allowed
  and a phone is paired, as before.

## Decisions for the person

- **An approved phone has the Mac app's rights** (T45, 2026-12-06, decided by Aziz, iOS owner;
  section at the top). Every phone-only refusal, allowlist, read-only view and confirmation is
  gone; identity, the approval step, the person's own switches on the Mac, consent the phone
  shows for itself, macOS privacy and other clients' rules stay. A new phone-only limit needs the
  owner's decision recorded here and in `tests/test_no_phone_only_refusals.py`.
- Phone pairing and signed approvals, no Face ID since 2026-11-04 (`verify/phone-approvals.md`).
- Notification replies without the live link and terminal input from a notification
  (`verify/notifications-trust.md`), applied as the same request over the link since T45.
- The Mac's folders on the iPhone (`folders`, 2026-12-04, decided by Aziz, iOS owner): a paired
  phone lists any folder the Mac's cmux app can read; the first-use alert informs since T45.
- None for the service: production builds use the production Worker
  (`https://mobile-api.cmux.dev`), and development builds use the dev Worker.

## API tokens (Settings > Developer, RFD 0183)

The Mac's Settings > Developer page makes, lists and revokes personal and team API tokens (`cmux_pat_`) and team
GitHub Actions rules (cmux#56806). Its page ops, `cmux.settings.tokens.state` and `cmux.settings.tokens.run`, are
served by the Mac's settings page bridge (`CmuxNextAgentIntegrations/SettingsDeveloperTokens.swift`), which runs
the bundled `cmux token ... --json`. No link service carries them yet, so the phone has no Developer tokens page.
That is a missing feature, not a limit: under T45 the owner's approved phone may make and revoke tokens as the
Mac app does, once a phone surface carries them.

Parity row: `verify/parity-mac/2026-11-25-developer-api-tokens.md`.

## The Share extension: photos, videos and files from other apps (`ios-share-extension`)

The system share sheet runs cmux's Share extension (`<app>.share`) in its own process. It reads the
shared items, lets the person pick Chief, an agent chat or a terminal and add a message, and hands the
job to the app through the App Group `group.<app>`. The extension holds no session, no link and no
keys: only the app sends, over the same link and the same requests a share from the app's own
composer makes (Chief `send`, the agent chat's upload and prompt, the terminal upload and a bracketed
paste). So the Mac sees nothing it would not see from the app itself, and this adds no phone-only
rule on the Mac.

| Threat | What stops it | What's left |
| --- | --- | --- |
| Another app or extension writes a job into the inbox | the App Group container is readable and writable only by apps signed by the team with that group in their entitlements; the app resolves the group only when its own signed entitlements carry it (`ShareSpace.resolver`) | none beyond the team's own apps |
| A job written while the phone is locked, or read by a later process | every job file is written with complete file protection (`.completeFileProtection`), so it exists only from an unlocked phone and cannot be read while it is locked | none |
| A job file name walks out of its folder (`../`) | `ShareInbox.commit` refuses a name that is not one plain path component; the app re-checks each name when it claims the job | none |
| A job sent to the wrong account | the job names the account the directory snapshot was written for; the app refuses a job for another account (`failureOtherAccount`), and signing out removes every job, the snapshot and the recents | none |
| A terminal gets input nobody meant to send | the terminal paste is bracketed (`paste: true`) and runs only when the app is active and not behind the app lock; the person picked that terminal and pressed Send in the sheet | the person reads what they send, as with the app's own paste |
| A job waits for days | jobs older than 7 days, and a half-written job older than an hour, are removed at the next look | none |
| The share URL (`<app>://share?job=UUID`) opened by another app | the URL only names a job; the app sends only a job it finds in its own inbox, so a forged URL sends nothing | none |
| The directory snapshot (workspace, tab and Mac names) in the App Group | written only by the app, with protection until first unlock so the sheet can list it; it holds names and ids, no content or credentials | names are readable by the team's other apps in that group |

Builds: the App Store and TestFlight configurations build without the extension until
`group.com.cmux.app` and the extension's profiles exist (`CMUX_MOBILE_SHARE_EXTENSION`,
`verify/share-extension.md`). A dev device build whose profile lacks the group installs the
extension, which then says sharing is not available in that build.
