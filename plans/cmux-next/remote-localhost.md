# cmux next: remote localhost for browser tabs

User request (2026-09-30): "chrome tabs need to be able to directly access
localhost from the workspace cmux tui computer associated with it (tab badge
to indicate), kinda like ssh tunnel thing ... implemented in secure way ...
incrementally adoptable way for cmux tui."

Status (2026-09-30): stages 1 to 3 are built. Stage 4 (WebKit) cannot be built
safely on current macOS (section 7): WebKit tabs keep "this Mac". Section 9
lists what is verified and what is not.

## 1. Which machine a tab uses

A browser tab's **machine** is the session (data-model.md 1.1) whose
localhost the tab sees:

- the tab's workspace's home session;
- in a mixed workspace, a tab that references another session uses that
  session (today only remote-terminal tabs reference other sessions, so a
  browser tab uses the home session).

The machine is identified by the daemon's `registry_id` (`DaemonStore.registryID`),
never by the Cloud machine id: a Cloud VM can be re-provisioned, and SSH
sessions have no Cloud id. When the machine is this Mac (the home session of
this app), nothing changes: localhost is this Mac.

A page cannot choose its machine. The App decides it from daemon state when it
creates the engine tab; no URL, header, or script can change it.

## 2. Which destinations go to the machine

Only loopback destinations, decided from the literal host with no DNS:

| Host | Goes to |
| --- | --- |
| `localhost`, `localhost.`, `*.localhost` | the machine (`localhost` tries 127.0.0.1, then ::1) |
| `127.0.0.0/8`, `::1`, `[::1]`, `::ffff:127.x.y.z` | the machine |
| everything else (public names, private LAN IPs, `127.0.0.1.nip.io`) | direct from this Mac |

Why literal names only: a DNS answer is controlled by whoever owns the name, so
routing by resolved address would let a public name (DNS rebinding) reach the
remote machine's loopback. The daemon applies the same rule again and refuses
anything else (section 4).

A second rule protects this Mac: in a remote-localhost tab, a public name that
resolves to this Mac's loopback (for example `127.0.0.1.nip.io`) is refused.
Such a page would otherwise reach this Mac's local services from a page served
by the remote machine. The in-process proxy (section 5) connects direct
destinations itself and refuses a connection whose peer is a loopback or
unspecified address.

### 2.1 The Cloud's browser and its egress switch

A browser tab opened for a Cloud chat (the tab with the cloud mark) is the
Cloud's browser. Where each page loads from — and which Chromium store holds
its cookies — is decided by the egress switch
(https://github.com/manaflow-ai/cmux/issues/76303,
https://github.com/manaflow-ai/cmux/issues/77330, `CloudBrowserEgress`). The
switch sits in the omnibar right before Annotate Page and shows the cloud while
the page on screen loads from the machine, the Mac while it loads from this
Mac. A click sends every site the other way; its menu (right click) offers all
three choices:

| Choice | Loopback names | Every other host |
| --- | --- | --- |
| Automatic (default) | the Cloud machine (derived store, `.loopbackOnly`) | this Mac (local profile store, `.noLoopback`) |
| Every site from the machine | the Cloud machine (derived store, `.none`) | the Cloud machine (derived store, `.none`) |
| Every site from this Mac | this Mac's loopback (local profile store, `.exceptCloudDesktop`) | this Mac (local profile store, `.exceptCloudDesktop`) |

Local cookies are never copied or synced to the Cloud VM or its derived store.
Instead, isolation is enforced by Chromium `CefRequestContext` store separation
on this Mac (`RemoteLocalhostStorePlan.plan(cloudEgress:url:)`):

- **Local-egress pages** (`.automatic` non-loopback and `.local`) run directly
  in the user's local cmux browser profile store (`machineStore == nil`), so
  sites like `github.com` use the user's local cmux browser cookies directly
  from this Mac with zero traffic touching the Cloud VM.
- **Cloud-egress pages** (`.automatic` loopback and `.cloud`) run strictly in
  the Cloud machine's derived store (`Profile-<uuid>-m-<hash(cloud-v2:id)>`)
  behind `RemoteLocalhostProxy`. That store has none of the user's local
  profile cookies, localStorage, caches or Service Workers, so even a
  compromised Cloud VM or `.cloud`-egressed MITM cannot read or abuse local
  session cookies.
- **Boundary enforcement:** In `.automatic` mode, `navigationGuard`
  (`.loopbackOnly` vs `.noLoopback`) cancels cross-boundary main-frame
  navigations and HTTP redirects in CEF's `OnBeforeBrowse` and recreates the
  page in a fresh renderer in the target store (`TabContentCache.reroute`, no
  `window.opener`, no shared JS heap/DOM, no POST body forwarding). Subresource
  requests from a Cloud `localhost` page stay in the derived store (no local
  cookies, `reachesPrivateNetworks: false`, pre-connect DNS filtering). Child
  tabs and popups (`window.open`, `target=_blank`, Command-click) synchronously
  inherit their opener's navigation guard in the CEF shim (`NavigationGuardTable`
  / `InheritNavigationGuard`) before their first `OnBeforeBrowse` runs, closing
  the cross-store race window; cross-store sized popups stay cancelled (fail
  closed), while cross-store tabs reroute cleanly on mount.

The choice is the machine's, not one tab's. Every egress switch change updates
or closes (`RemoteLocalhostProxy.closeListener` when switching to `.local`) the
Cloud machine's derived proxy listener, ends connections opened on the old
route (`dropConnections`), and recreates the machine's open tabs
(`TabContentCache.reroute`) in their new store and guard so the Cloud machine's
`localhost` and this Mac's never share cookies, caches or Service Workers. It is
kept in UserDefaults (`cmux.next.browser.cloudEgress`) across relaunches;
`debug.remote-localhost` reports it as `cloud_egress`. A restored Cloud browser
tab stays blank (`.blank`) until its proxy machine registers again, never
falling back into the person's main Mac browser profile.

What keeps the rebinding and proxy-bypass protection of this section:

- Every remote/Cloud browser Chromium request context sets
  `webrtc.ip_handling_policy = "disable_non_proxied_udp"` (`ContextProxyFor`),
  so WebRTC UDP cannot bypass the proxy or leak this Mac's IP/LAN.
- Automatic and "this Mac" resolve names up front (`getaddrinfo`) and check
  every candidate IP before opening a TCP socket (failing closed on unresolved
  names, with no TCP handshake to refused addresses so there is no port-scan
  oracle and no pollution of `CmuxEgress.allowNamed`). Automatic refuses this
  Mac's loopback and private/special networks (RFC 1918, link-local,
  100.64.0.0/10, 198.18.0.0/15, fc00::/7, fe80::/10, fec0::/10, NAT64
  `64:ff9b::/96`, 6to4 `2002::/16`, IPv4-mapped/translated forms, multicast):
  its localhost pages are served by the Cloud machine and must not reach the
  person's LAN or tailnet through this Mac. "This Mac" is the person's choice
  to browse as this Mac, so it may. "This Mac" reaches this Mac's loopback only
  when the page named it outright (`localhost`, `127.x`, `::1`), and never the
  proxy's own listeners.
- "Every site from the machine" resolves nothing here: the app's proxy hands
  every target to the Cloud v2 bridge's proxy as the name the page used. The
  machine resolves the name itself and checks the raw IPv4/IPv6 bytes before
  connecting (cloud-ts `apps/machine/src/ext/net.ts` `tunnelTarget` /
  `egressAllowed`, catching hex IPv4-mapped `::ffff:a9fe:a9fe`, non-compressed
  `0::1`, NAT64, IPv4-translated and 6to4 forms): a public name that resolves
  to the machine's loopback is refused, as are link-local and metadata
  addresses (169.254.0.0/16, fe80::/10, fc00::/7), the unspecified address and
  multicast. Where the control plane or the machine does not carry public
  hosts (capability `netEgress`), the bridge's proxy refuses them (`403`,
  `X-Cmux-Reason: unsupported`) and the tab shows that error, never a silent
  load from this Mac.
- The tunnel stays its owner's: the control plane checks the machine is the
  caller's before it passes the request on.

The table above still holds for SSH and remote Mac machines, which have no
switch.

## 3. Storage

The browser profile stays the only storage key (data-model.md 5), with one
exception. A tab whose machine is remote and whose main-frame URL is a loopback
origin uses a **derived store**: browser profile x machine `registry_id`.

- Chromium: a separate request context in `Profile-<profile uuid>-m-<16 hex of
  sha256(registry_id)>` (a direct child of the Chromium root, which Chrome style
  requires), with the proxy configuration of section 5.
- WebKit: none; WebKit tabs cannot forward (section 7).

So `localhost:3000` cookies, localStorage and service workers of build-box
never mix with those of this Mac or of another machine, and a github.com login
stays shared by every tab of the profile.

A navigation that crosses the boundary (a typed URL or a link from
`localhost:5173` to github.com, or the reverse in a remote workspace) cannot
stay in the same engine tab, because an engine tab has one store. The shim
cancels such a main-frame navigation (`cmux_shim_set_navigation_guard`) and the
App re-creates the engine tab in the other store with the target URL. Back and
forward history does not cross the boundary. Subresources do not switch: a
localhost page's requests to public hosts go direct (through the guard of
section 2), and a public page's requests to localhost in a remote workspace are
refused rather than sent to this Mac.

## 4. Transport: `loopback-forward-v1` (cmux-tui, stage 1, landed)

The existing authenticated control connection gains multiplexed TCP streams
(spec: `cmux-tui/spec/commands.md` "Loopback forwarding"). It rides every
transport the app already uses (the local socket, the local socket of
`cmux-tui remote connect ssh://…` for SSH machines, and the Cloud link), so
there is no new listening socket on the remote, no new credential, and no SSH
port forward.

- **Off unless asked.** Advertised in `identify`; a connection gets it only
  after a Unix client echoes it in `set-client-info` (WebSocket clients never
  do). `server.loopback_forward` in cmux-tui.json is `true`, `false`, or
  `{enabled, allow_ports, deny_ports}`; deny wins, an invalid value turns it
  off, and the daemon's own WebSocket control port is always denied.
- **Loopback only.** The daemon classifies the host with the rule of section 2,
  never resolves DNS, and checks the connected peer again, so a buggy or
  malicious client cannot reach another host.
- **Streams.** `loopback-open {stream, host, port, window}` then base64
  `loopback-data`, `loopback-credit`, `loopback-shutdown` (half close),
  `loopback-close`; events `loopback-data`, `loopback-credit`, `loopback-eof`,
  `loopback-closed {error?}`. Data, EOF and close of one stream stay ordered.
- **Flow control.** Credit windows in both directions: the daemon reads the
  target only while the client granted credit, the client sends at most the
  daemon's 256 KiB window before credit returns, and a client that exceeds it
  loses the stream. At most two frames per stream wait in the daemon's writer.
- **Limits.** 128 streams per connection, 512 per daemon, 64 KiB frames, 3 s
  connect timeout. Forwarded bytes skip the surface-operation queue and its
  budget.
- **Audit.** `loopback-status` returns the last 256 finished or refused
  connections; the daemon logs one line per record.
- **Cloud lanes.** Every `loopback-*` line uses the bulk lane in both
  directions (`cmux-remote/src/mux_lanes.rs`), so forwarded bytes stay in order
  and never queue ahead of keystrokes.

Why not the existing protocol-5 `tcp-tunnel` routes: they exist only inside a
`cmux-tui remote` secure session. The app reaches Cloud machines through the
link's local v12 socket and local daemons through the plain Unix socket, so a
v12 channel is the one path every session already has. Base64 in JSON costs
about 35 % on the wire; the carrier (Unix socket or the Cloud link) is not the
bottleneck for dev-server traffic.

## 5. App transport (stage 2)

Chromium's network service runs in a helper process, so bytes must leave it
through a proxy. Chromium has no Unix-socket proxy on macOS, so the proxy is
**one 127.0.0.1 listener per machine on a random port inside the app
process**, authenticated by **the peer process**:

- The derived store's proxy setting names its machine's listener, so the
  port is the route. A connection is accepted only when the kernel reports
  that this app's process or one of its child processes (the Chromium
  helpers) owns the peer socket (`PeerProcess`, libproc). Other users' and
  other apps' processes are refused.
- Why not proxy credentials: Chrome-style CEF never calls
  `CefRequestHandler::GetAuthCredentials` for a proxy challenge (verified live
  on 2026-09-30: every request arrived without `Proxy-Authorization` and the
  handler never ran), so a per-launch secret cannot reach Chromium without a
  fork patch. The proxy keeps a credential listener (`start`, a random user
  name per machine plus a per-launch secret) for clients that can answer a
  challenge, such as WebKit's `ProxyConfiguration` later.
- A page in any store cannot use a machine listener directly: its own fetch
  to `127.0.0.1:<port>` arrives in origin form, which the proxy refuses (only
  `CONNECT` and absolute-form requests are proxied), and fetch cannot send
  `CONNECT`.
- The derived request context sets `proxy = {mode: fixed_servers, server:
  http://127.0.0.1:<port>, bypass_list: "<-loopback>"}`, so Chromium sends
  loopback destinations to the proxy too (it bypasses them by default) and
  every other destination as well, which is what lets the proxy apply the
  section 2 guard. QUIC is off for proxied traffic.
- The proxy handles `CONNECT` (HTTPS, WebSocket, HTTP/2 over TLS) as a byte
  tunnel and absolute-form HTTP/1.1 (plain `http://localhost` pages) by
  rewriting the request line to origin form with `Connection: close`, then a
  byte tunnel. WebSockets, SSE, Vite and Next HMR, and large uploads are plain
  byte streams to it. Many parallel connections are many streams.
- Loopback targets open a `loopback-forward-v1` stream on a dedicated daemon
  connection per machine (`LoopbackForwardClient`), so forwarded bytes never
  delay terminal traffic on the control connection.
- A dropped daemon connection fails every open stream: the browser connection
  closes and new requests get a `502` page that names the machine and the
  reason. There is never a fallback to this Mac's localhost. The next request
  reconnects.

A CEF fork hook (a network interceptor or a custom URLLoaderFactory for these
hosts) would remove the listener. It is not needed for correctness with the
peer-process check and the guard, costs a fork patch per Chromium upgrade, and
is recorded as a follow-up for the fork owner.

## 6. UI (stage 3)

- A tab whose machine is remote shows the machine name as a subtle gray chip
  in the tab strip and in the omnibar, only while the page is a loopback
  origin. The chip tooltip says "localhost is build-box".
- When the machine's daemon lacks `loopback-forward-v1`, the chip says
  "localhost = this Mac" and the tooltip asks to update that machine
  (`DaemonService.missingCapabilityMessage`). Nothing else changes.
- Settings in cmux.json: `browser.remoteLocalhost` (`true` by default; `false`
  turns the feature off everywhere, and localhost is this Mac again, shown by
  the chip) and `browser.remoteLocalhostWorkspaces` (per-workspace override by
  qualified workspace key, `true` or `false`). The override moves to personal
  state later (data-model.md, owned by the profiles work).

## 7. WebKit (stage 4): not built, unsafe on current macOS

The plan was the same proxy through `WKWebsiteDataStore.proxyConfigurations`
(macOS 14+, an HTTP CONNECT `nw_proxy_config` with the credential listener
of section 5, since the WebKit networking process is not a child of the app
and fails the peer-process check), a derived store per profile x machine
(`WKWebsiteDataStore(forIdentifier:)`) and `decidePolicyFor` for the store
boundary.

It does not work: Network.framework never sends loopback destinations to a
per-store proxy. `scripts/cmux-next/webkit-loopback-proxy-probe.swift` loads
URLs through such a store (failover off, credentials set, loopback names as
match domains) and reports whether the proxy saw each one. On macOS 27.0
(26A428), 2026-09-30:

| URL | Result |
| --- | --- |
| `http://localhost:P/`, `http://localhost.:P/`, `http://127.0.0.1:P/`, `http://[::1]:P/` (also `127.0.0.2`, `[::ffff:127.0.0.1]`) | direct: WebKit connected to this Mac's loopback |
| `http://foo.localhost:P/`, `http://example.com/` | proxied (CONNECT, also for plain HTTP; a Basic 407 challenge is answered) |

So a WebKit tab of a remote machine would reach this Mac's `localhost:3000`
while the page and badge claim the machine: the silent wrong-machine case
section 2 forbids. Rewriting loopback URLs to a `*.localhost` name would
route the main frame, but the origin changes (cookies, CORS, OAuth
redirects, dev-server host checks) and absolute subresource URLs to
`localhost` still go to this Mac. There is no public WebKit API for a
network interceptor on http(s).

Result: WebKit tabs of a remote machine keep "this Mac" with the tooltip
"WebKit tabs cannot use <machine>'s localhost yet. Open it in Chromium."
(`RemoteLocalhostFallback.webKit`). Re-run the probe on a new macOS; if it
reports every loopback URL as proxied, build the plan above.

## 8. Security analysis (relay rules, skills/cmux-socket-policy)

The direction is app to daemon: the app opens streams on a daemon it already
controls. The remote side can never open a stream toward this Mac.

- **Local command or content execution.** No command runs anywhere. The daemon
  only connects TCP sockets to its own loopback. On this Mac the only effect is
  that a browser page renders bytes served by the remote machine's loopback, in
  a store isolated per machine; it cannot reach this Mac's loopback (section 2
  guard) or this Mac's cookies for other machines.
- **Access to unowned objects.** Streams are connection-scoped: a stream id is
  looked up per (connection, stream) and ends with the connection. A client
  already holds full daemon authority (remote-daemon.md, authority boundary),
  and forwarding adds no new authority on the daemon, but it stays off until
  the client opts in and can be turned off per machine.
- **Local-state exposure.** The remote learns only what a browser sends to a
  localhost origin in the derived store: no cookies of other stores, no app
  state (the proxy strips `Proxy-Authorization` and other proxy fields).
- **Buggy client.** The daemon refuses non-loopback targets, DNS names other
  than `localhost`, denied ports, oversized frames and window violations,
  whatever the client sends.
- **Malicious page.** It cannot choose the machine (section 1), cannot speak
  proxy form to a machine listener, cannot use DNS rebinding to reach either
  loopback, and cannot read another machine's localhost storage.
- **Tabs of different machines** use different stores and different proxy
  routes; a machine listener port maps to exactly one machine.

## 9. Code, verification and open items

| Piece | Where |
| --- | --- |
| Daemon channel | `cmux-tui/crates/cmux-tui-core/src/server/loopback_forward.rs` (+ `_tests.rs`), lanes in `cmux-remote/src/mux_lanes.rs`, config in `cmux-tui/src/config.rs` |
| Daemon client | `CmuxNextDaemon/Loopback/` (`LoopbackForwardClient`, `LoopbackStream`) |
| Proxy | `CmuxNextRemoteLocalhost` (`RemoteLocalhostProxy`, `ProxyConnection`, `LoopbackHost`) |
| Chromium | shim `CEFShim/src/shim_proxy.mm` (context proxy, navigation guard), `BrowserMachineStore`, `CEFProfileStorage.cachePath(for:machineKey:)` |
| App | `CmuxNextApp/RemoteLocalhost/` (route, store plan, badges), `TabContentCache.reroute` |
| Settings | `browser.remoteLocalhost`, `browser.remoteLocalhostWorkspaces` (`CmuxNextSettings/RemoteLocalhostSetting.swift`) |

`debug.remote-localhost` on the app socket reports the machine listener
ports, counters, the last 32 proxy outcomes and the store plan of each
remote tab.

Deleting a browser profile deletes its derived stores with its own store
(`BrowserProfileStorageCleanup`, `DeleteProfileDerivedStoresTests`): at
once when Chromium has not opened any of them in this process, else at the
next launch.

Verification harness: `RemoteLocalhostLiveTests` (skipped unless
`CMUX_RL_LIVE_SOCKET` names a cmux-tui socket) runs a node script through the
proxy: HTTP, SSE, WebSocket over CONNECT, 4 MiB down, 8 MiB up, 48 parallel
requests, refused ports, the rebinding guard, and a daemon restart in the
middle of an open stream. DEBUG builds accept
`CMUX_NEXT_REMOTE_LOCALHOST_DEBUG_SOCKET=<cmux-tui socket>`: tabs of this Mac
then use that daemon's machine, so the Chromium path can be checked with a
second daemon without a Cloud machine.

Open items:
- The first request of a new derived store: the shim sets the proxy
  preference in `OnRequestContextInitialized`, before CEF creates the store's
  first browser, and Chromium persists it in the store's `Preferences`. In
  the live check the very first request of a new store reached the proxy. If
  Chromium ever created the network context before the preference, the first
  request could go direct; a fork hook (proxy config at context creation)
  would close this for certain.
- Peer-process trust means any process this app spawns (a terminal shell is
  a child of the daemon, not of the app, so it is not trusted) could use a
  machine listener. Only Chromium and WebKit helpers are app children today.
- WebKit cannot forward on current macOS (section 7); the probe script
  shows when that changes.
- Cloud machines get `loopback-forward-v1` only after their image's cmux-tui is
  upgraded (plans/cmux-next/cloud-ios.md, remote compatibility).
- A palette action and CLI verb for the per-workspace override are not built;
  cmux.json is the only switch.
