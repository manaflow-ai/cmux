# SSH remotes

A person adds a Mac or a Linux machine they reach over SSH, and agent threads run there. The
remote runs the same engine as the Mac. Nothing on the remote downloads anything: the Mac copies
its own engine bundle over SSH.

## Who runs ssh

Upstream, the desktop shell ran ssh (`apps/desktop/src/ssh/DesktopSshEnvironment.ts`) and handed
the page a tunnel URL and a bearer token through its preload bridge. cmux has no such shell: the
page runs in the app's web view and the Swift host only relays engine traffic. So the **engine on
the Mac** runs ssh itself, with the same launcher code (`packages/ssh`). This keeps all SSH logic
in one process, needs no new Swift, and gives every client of the Mac engine (the page, the
phone, Chief) the remote through one URL.

```
page / phone / Chief
   |  (this engine's own credential)
Mac engine  /api/cmux/ssh/remotes/<key>/...   proxy, adds the remote bearer token
   |  ssh -L <local port>:127.0.0.1:<remote port>   (user's ssh config, keys, agent)
remote engine  ~/.cmux-engine/bundles/<id>/node .../server/bin.mjs serve --host 127.0.0.1
```

## Flow (`POST /api/cmux/ssh/ensure {target}`)

1. **Probe** (`packages/ssh/src/bundle.ts` `probeRemotePlatform`): one ssh command prints
   `uname -s`, `uname -m` and whether the host uses musl. Targets: `darwin-arm64`, `darwin-x64`,
   `linux-x64`, `linux-arm64` (glibc). Anything else fails with a message that names the host's
   OS and CPU.
2. **Pick the local bundle** (`resolveLocalBundle`), first match wins:
   `$CMUX_ENGINE_REMOTE_BUNDLES_DIR/<target>.tar.gz`, `$CMUX_ENGINE_REMOTE_BUNDLES_DIR/<target>/`,
   then the bundle this engine runs from when the host has the Mac's own target. Without
   `CMUX_ENGINE_REMOTE_BUNDLES_DIR`, the directory is `engine-remotes/` beside the app's `engine/`
   bundle (`Contents/Resources/engine-remotes`). No bundle: "This cmux build has no engine for
   `<target>` hosts".
3. **Content id**: a directory bundle is hashed (sha256 over sorted paths, exec bits, file
   contents and link texts; first 32 hex digits). It is packed once into
   `<state dir>/ssh-remotes/bundle-archives/<id>.tar.gz` (kept until a newer bundle replaces it).
   A shipped `.tar.gz` is named by its own sha256.
4. **Copy with resume**: the host reports `present` when `~/.cmux-engine/bundles/<id>/.install-complete`
   holds the id, else the size of `~/.cmux-engine/bundles/.incoming-<id>.tar.gz`. The Mac streams
   the archive from that byte (`cat >>` over ssh), so an interrupted copy continues where it
   stopped. The host then checks the archive's sha256, unpacks it into a staging directory, runs
   `node --version` from it (proves the libc and CPU match), writes `.install-complete` and moves
   it into place. Needs `sh`, `tar`, `gzip`, `sha256sum` or `shasum` on the host; no Node, curl or
   network.
5. **Start** (`packages/ssh/src/tunnel.ts` launcher, unchanged upstream logic): the runner script
   now execs `<bundle>/node <bundle>/server/bin.mjs "$@"`; the launcher reuses or starts
   `serve --host 127.0.0.1 --port <free port> --base-dir ~/.cmux-engine`, waits for readiness,
   and records ownership so a disconnect stops only the server this Mac started.
6. **Tunnel**: `ssh -N -L` to a free local port, kept by the engine until disconnect or exit.
7. **Pair**: over ssh, `bin.mjs auth pairing create` prints a one-time credential; the Mac
   engine exchanges it at the remote's `/oauth/token` for a bearer token with the standard client
   scopes and keeps it in `<state dir>/ssh-remotes/credentials.json` (0600). It re-pairs when the
   token is near expiry or stops working. Clients never see this token.
8. **Serve**: `/api/cmux/ssh/remotes/<key>/<path>` forwards HTTP and WebSocket traffic to the
   tunnel with the remote bearer token. The key is the first 16 hex digits of sha256 of the
   target (alias, host, user, port).

## API (this engine's credential; needs full-control scopes)

| Route                                  | Body              | Answer                                                           |
| -------------------------------------- | ----------------- | ---------------------------------------------------------------- |
| `GET /api/cmux/ssh/hosts`              |                   | hosts from `~/.ssh/config` and `known_hosts`                     |
| `POST /api/cmux/ssh/resolve`           | `{alias}`         | `ssh -G` resolution                                              |
| `POST /api/cmux/ssh/ensure`            | `{target, pair?}` | `{key, target, proxyPath, remotePort, remoteServerKind, paired}` |
| `POST /api/cmux/ssh/disconnect`        | `{target}`        | 204; stops the server this Mac started, forgets the token        |
| `GET /api/cmux/ssh/remotes`            |                   | saved remotes, `connected`                                       |
| `* /api/cmux/ssh/remotes/<key>/<path>` |                   | the remote engine                                                |

A proxied request authenticates to this engine with its `wsTicket`, Authorization header or
cookie; the proxy removes `wsTicket`, `dpop`, cookies and Authorization before it forwards. Errors
are `{error: {reason, message}}` with 401, 403, 404 or 502.

## Web UI

The existing "Add environment" dialog has an SSH mode that needed the desktop shell.
`apps/web/src/cmux/sshGateway.ts` implements the same bridge methods on top of the routes above,
used when the cmux page bridge exists (`sshBridge()`). The connection code then treats the remote
as an SSH environment whose base URL is `http://engine.cmux.invalid/api/cmux/ssh/remotes/<key>/`,
so its traffic goes through the Swift bridge like any engine request and the page holds no token
(its bearer field holds the placeholder `cmux-engine-held`, which the bridge strips).

## Errors a person sees

- SSH login needs a password or passphrase: "cmux signs in with your SSH keys and agent only ..."
  (the engine has no window to ask; ssh always runs in BatchMode).
- Unknown or changed host key: upstream's message telling the person to run `ssh <host>` once in
  a terminal and check the fingerprint. cmux never accepts host keys itself.
- Unsupported host (Windows, musl, other CPU) and missing bundle: see steps 1-2.
- Copy interrupted: "Adding the machine again resumes the copy."
- Damaged copy: checksum mismatch; the partial file is removed.

## Not done

- Password and keyboard-interactive login (upstream's in-app prompt). Keys and agent only.
- Old bundles on the host are not deleted (each is about 400-500 MB unpacked).
- Two Macs copying the same id to one host at the same moment can interleave appends; the
  checksum then fails and the next attempt starts over.
- Windows hosts.
