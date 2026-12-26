# cmux-tui

`cmux-tui` is the Rust TUI multiplexer in this repository. It keeps a tree of machines, sessions, workspaces, screens, panes, tabs, terminals, and browsers. Its public CLI and SDKs expose those resources through `cmux.protocol/2`.

## Documentation

- [Docs index](docs/README.md)
- [Getting started](docs/getting-started.md)
- [Remote daemon and clients](docs/remote.md)
- [Remote workspace RPC contract](spec/remote-rpc.md)
- [Concepts](docs/concepts.md)
- [Keyboard](docs/keyboard.md)
- [Mouse](docs/mouse.md)
- [Configuration](docs/configuration.md)
- [Machines and remote sessions](docs/machines.md)
- [Public CLI](spec/cli.md)
- [SDK contract](spec/bindings.md)
- [Public resource protocol](spec/resource-api-v2.md)
- [Raw control protocol](docs/protocol.md)
- [Browser panes](docs/browser-panes.md)
- [Agent hooks](docs/agent-hooks.md)

## Build

Builds need the Zig version that `ghostty-next/build.zig.zon` names (`minimum_zig_version`), a Rust toolchain, and the `ghostty-next` and `ghostty` submodules initialized (`git submodule update --init ghostty ghostty-next`). The `ghostty-vt-sys` crate builds `libghostty-vt.a` from `ghostty-next` (manaflow-ai/ghostty-next) with Zig before compiling the Rust crates, and fails with a message when that submodule is missing or empty. The shell-integration scripts still come from `ghostty`.

```bash
cd cmux-tui
cargo build -p cmux-tui
```

## Linux packages

Published Linux builds for x86_64 and arm64 are available as signed `.deb` and
`.rpm` packages. The static installer can configure the package-manager source,
stage the archive keyring, and install the exact package named by the signed
release file with `--system`; without it, the installer keeps the binary in the
user's `~/.cmux/bin` directory.

```bash
curl -fsSL https://cmux.com/tui/install-static.sh | sh -s -- --system
```

## Run

`machine-agent` is available only on Unix platforms.

```bash
cd cmux-tui
cargo run -p cmux-tui
cargo run -p cmux-tui -- --session agents
cargo run -p cmux-tui -- server start --session agents
cargo run -p cmux-tui -- server status --session agents
cargo run -p cmux-tui -- server stop --session agents
cargo run -p cmux-tui -- attach --session agents
cargo run -p cmux-tui -- attach --session agents --terminal <terminal-id>
cargo run -p cmux-tui -- machine-agent --session agents
```

The default session is `main`. A normal interactive run starts or reuses a
detached owner, so detaching the TUI with prefix `d` (`Ctrl-b d` by default)
keeps the session alive. See [session and socket selection](docs/getting-started.md#sessions-and-sockets)
for the default path and `--socket <path>`.

`daemon start` runs a headless owner in the foreground. `daemon ensure`
starts or reuses a detached owner without attaching a TUI. The source binary
`cmux-tui` also accepts `server` for this lifecycle (as in the examples above);
use `daemon` with packaged `cmux`, where `server` manages machines. The older
`--headless` spelling remains a compatibility alias.

`attach --terminal <id>` attaches one PTY terminal by its stable ID from `cmux terminal list`. It uses the full host terminal without the sidebar, status bar, pane border, or other tabs.

Pane layout stays tiled by default. Press `Ctrl-b g` to append a terminal to the right at two-thirds of the viewport width. The existing layout keeps its width, so a continuous horizontal scrollbar appears in the status bar. Focusing a pane reveals it with an animated viewport movement. `Ctrl-b N` or `Alt-n` reapplies Zellij's automatic layout inside the focused horizontal column. `Ctrl-b +` and `Ctrl-b -` grow and shrink the focused split or column. `Ctrl-b U` undoes the latest structural layout action on the focused screen; undoing pane creation asks for confirmation before closing the pane.

The public control CLI is noun-first:

```bash
cmux workspace create --name api
cmux workspace current run -- cargo test
cmux terminal term_0123456789abcdef0123456789abcdef screen read
cmux session current events --jsonl
```

Use `cmux daemon start|status|stop|reload-config` for one named local durable
session. `daemon stop` is idempotent when absent and preserves saved topology.
Shared routing options can precede the scope, as in
`cmux --session agents daemon status`. Lifecycle JSON errors use stable codes
and do not expose raw transport or server error text.
Use the `remote` command group for authenticated network access:
`cmux remote connect|ssh|forward|browser-proxy|rpc`, `remote enroll`, and
`remote known-daemons`. `remote stop` stops only a replaceable SSH sidecar.
Use `daemon stop` for a listener owned by `daemon start`; it also stops the
local owner and its workspaces. Start the owning process with `daemon start`
and explicit remote-listener flags.
The old top-level remote commands and `remote-stop` remain compatibility
aliases for one release cycle. Set `server.detached_owner` to `false` to use
an in-process interactive owner; see [configuration](docs/configuration.md).

Cloud links can share one user-space WireGuard peer through `cmux wg hub`.
The hub reads an owner-only WireGuard config, exposes an owner-only Unix SOCKS5
socket, and accepts only literal IP addresses inside `AllowedIPs`. Clients use
`remote connect --wireguard-hub <socket>`. Packagers must check that
`remote-probe --json` reports both the `wireguard-hub` and `browser-proxy`
capabilities before they ship a desktop build that requires private Cloud
routes.

Resource IDs are opaque typed strings. Selectors also accept `current` or an exact name. Duplicate names return `selector.ambiguous` with every candidate ID; use an ID to choose one. Prefix a reserved or ID-shaped name with `name:`.

Packaged builds can run as `npx cmux`. The optional machine rail lets that local client switch among the current session, Unix sockets, and SSH sessions. It is disabled by default and activates when machine sidebar settings or a valid `machines` entry enable it. Packaged releases install a pinned remote binary when needed; source builds require the exact matching binary remotely. SSH remains noninteractive with strict host-key checking and disabled forwarding. See [Machines and remote sessions](docs/machines.md).

```bash
npx cmux
npx cmux machine-agent --session agents
npx cmux ssh dev@buildbox --session agents
ssh -T dev@buildbox cmux relay --session agents
```

The Unix-only `machine-agent` shares an existing local session through one outbound SSH registration with cmux.cloud. It prints a one-time pairing code and opens no listener. The final command is a low-level raw JSON-lines diagnostic. Use the machine rail or `cmux ssh` for the managed remote lifecycle.

Use `--term <value>` to set `TERM` for child PTYs. Without it, children get `xterm-256color`; `CMUX_TUI_TERM` can override the terminal runtime default, with `CMUX_MUX_TERM` retained as a legacy fallback.

## Browser ownership

Browser tabs are attach-only. cmux-tui never discovers or launches Chrome and never owns browser profiles, cookies, or targets. A live cmux-browser process publishes its ephemeral loopback CDP endpoint and stable tab-to-target mapping over the trusted local control socket. If that provider disappears, the canonical tab and layout remain and reconnect when the provider returns. `CMUX_MUX_CDP_URL` remains an explicit development-only endpoint.

cmux-browser starts its bundled TUI with the upstream Vercel `agent-browser` provider enabled. New terminal shells inherit a caller-local agent-browser session and a `browser.provider` plugin backed by the same cmux-browser process, so ordinary `agent-browser snapshot`, `click`, `fill`, and related commands operate on a browser tab in that terminal's canonical workspace instead of spawning or auto-discovering another Chrome. Selection is deterministic and does not read any frontend's active/focus state; set `CMUX_TUI_BROWSER_TAB_ID` to choose an exact stable tab when a workspace contains several browser tabs.

## Development

### Source and test ownership

The Rust package name and the source directory differ. Start from the
package manifests rather than guessing a test target from the file path.

| Change | Start here | Focused test (from `cmux-tui/`) |
|---|---|---|
| CLI grammar and commands | [`cli.rs`](crates/cmux-tui/src/cli.rs), [`cli/command.rs`](crates/cmux-tui/src/cli/command.rs) in the [`cmux-tui-lib` package](crates/cmux-tui-lib/Cargo.toml) | `cargo test -p cmux-tui-lib --lib -- <filter>` |
| Executable and CLI integration | [`src/bin/cmux-tui.rs`](crates/cmux-tui/src/bin/cmux-tui.rs), [`tests/it/main.rs`](crates/cmux-tui/tests/it/main.rs) in the [`cmux-tui` package](crates/cmux-tui/Cargo.toml) | `cargo test -p cmux-tui --test it -- cli::` |
| Terminal tree, PTYs and daemon | [`cmux-tui-core`](crates/cmux-tui-core/src/lib.rs) | `cargo test -p cmux-tui-core -- <filter>` |
| Agent session runtime | [`acpmux`](crates/acpmux/src/lib.rs) | `cargo test -p acpmux -- <filter>` |

The program's library root is [`crates/cmux-tui/src/main.rs`](crates/cmux-tui/src/main.rs),
even though its Cargo package is `cmux-tui-lib`. Most files in
`crates/cmux-tui/tests/` are modules of the single integration target `it`;
filter by the module name (for example `cli::`). Tests explicitly declared
as separate `[[test]]` targets in the binary package's manifest keep their
own target names. For a particular change, use the matching package and test
filter before running the wider suite.

```bash
cd cmux-tui
cargo test
```

The smoke scripts expect a built `cmux-tui` binary unless `CMUX_TUI_BIN` is set.

```bash
cd cmux-tui
cargo build -p cmux-tui
python3 scripts/smoke-tui.py
python3 scripts/smoke-attach.py
```

### Try a CLI change without an app build

Run the binary you built straight from your checkout (`./target/debug/cmux-tui`,
or `cargo run -p cmux-tui --bin cmux-tui -- <args>`). To try the CLI or daemon
change in the app, run `cmux app try .` from your checkout: it uses an isolated
copy of NEXT rather than replacing or restarting the person's installed app.
See the [root verification rules](../AGENTS.md#the-loop-use-it-first-then-test).
