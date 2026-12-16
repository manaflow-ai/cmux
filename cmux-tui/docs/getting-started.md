# Getting started

## Prerequisites

Builds need the Zig version that `ghostty-next/build.zig.zon` names (`minimum_zig_version`), a Rust toolchain, and the `ghostty-next` and `ghostty` submodules (`git submodule update --init ghostty ghostty-next`). `ghostty-vt-sys` compiles `libghostty-vt.a` from `ghostty-next`, so an uninitialized submodule fails before the TUI starts; the shell-integration scripts come from `ghostty`. The first `cargo run` below compiles the TUI and then starts it.

## Local session

A normal interactive run starts or reuses a detached headless session owner and
opens the TUI as a client.

```bash
cd cmux-tui
cargo run -p cmux-tui
cargo run -p cmux-tui -- --session agents
```

The default session is `main`. With the default configuration, the owner and
its terminals keep running after the TUI detaches. To reconnect, run the same
command again. To stop the owner explicitly, use `cmux daemon stop --session main`.

Use one command for the common interactive case. The owner lifecycle stays
explicit when you split it across terminals:

| Command | Behavior |
| --- | --- |
| `cmux` | Create or attach the interactive default `main` session. |
| `cmux --session NAME` | Create or attach the named interactive session. |
| `cmux daemon ensure --session NAME` | Start or reuse a detached headless owner without opening a TUI. |
| `cmux daemon start --session NAME` | Run a headless owner in the foreground. |
| `cmux attach --session NAME` | Attach an existing owner; it does not create one. |

Use the first two forms for interactive work, `daemon ensure` for unattended
start-or-reuse, or `daemon start` when an external supervisor must own the
process lifecycle.

To run a foreground owner, start it in one terminal:

```bash
cmux daemon start --session agents
```

Then attach from another terminal:

```bash
cmux attach --session agents
```

The foreground owner must stay supervised by the caller. Wait for its readiness
before attaching; `attach` alone does not start an owner.

Press `Ctrl-b` to reveal the active prefix commands in the bottom bar. Press `Ctrl-b ?` for the full scrollable shortcut list. Right-click a pane for pane actions, or anywhere in the sidebar for sidebar actions; hold Shift while right-clicking when an inner terminal app owns mouse input.

Use `--term <value>` to set `TERM` for child PTYs. Without it, children get `xterm-256color`; the terminal runtime also honors `CMUX_TUI_TERM` when no CLI value is supplied, with `CMUX_MUX_TERM` retained as a legacy fallback.

## Durable server and attach

Several ordinary `cmux` runs for the same session share one detached owner.
Set `{"server":{"detached_owner":false}}` in the [configuration](configuration.md)
to host the session inside the first TUI process instead. In that mode the
session ends when its owning process exits. Ephemeral state and modes that
require an in-process owner also use the in-process path.

`daemon start` starts only the mux backend and control socket, in the
foreground. `daemon status` checks it, `daemon stop` stops it, and `attach`
opens a TUI on the session. The `cmux-tui` source binary also accepts the
`server` spelling for these lifecycle commands; use `daemon` with packaged
`cmux`, where `server` manages machines.

```bash
cd cmux-tui
cargo run -p cmux-tui -- server start --session agents
```

Attach a TUI to that session from another terminal.

```bash
cd cmux-tui
cargo run -p cmux-tui -- attach --session agents
```

Detach from an attached TUI with prefix `d`. With default keys, that is `Ctrl-b d`. The server keeps running, and another `attach` reconnects to the same tree. PTY tabs attach with a Ghostty VT-state replay followed by a live output stream.

PTY programs may emit inline images with the Kitty graphics protocol. cmux-tui preserves those images across local, attached, and remote sessions when the outer terminal supports Kitty graphics, subject to the configured replay and transport byte limits; graphics beyond the replay budget may be omitted.

Attach one terminal without the sidebar, status bar, pane border, or other tabs:

```bash
cargo run -p cmux-tui -- attach --session agents --terminal <terminal-id>
```

Use the noun-first public CLI to inspect or automate individual resources:

```bash
cargo run -p cmux-tui -- workspace list
cargo run -p cmux-tui -- workspace current run -- cargo test
cargo run -p cmux-tui -- terminal term_0123456789abcdef0123456789abcdef attach --jsonl
```

Resource selectors accept a typed opaque ID, `current`, or an exact name. Names need not be unique. An ambiguous name returns every candidate ID without changing state.

## Remote machines

The optional machine rail keeps rendering local while it connects individual sessions through Unix sockets or SSH. It is disabled for the default local run and activates when machine sidebar settings or a valid `machines` entry enable it. The SSH connector checks the remote binary, installs the pinned packaged binary when needed, starts the named headless mux and sidecar, and reconnects without nesting a second TUI. Source builds require the exact matching binary to be installed remotely. See [Machines](machines.md).

Packaged clients use the same configuration and can start with:

```bash
npx cmux
```

See [Machines](machines.md) for Unix and SSH examples, rail input, and remote setup.

To share an existing local session through cmux.cloud without a public listener, run its outbound machine agent separately:

```bash
npx cmux machine-agent --session agents
```

Run this command from an interactive terminal with `/dev/tty`; the agent fails closed without a controlling terminal, including on reconnects. The first registration prints the one-time code used by `+ ssh host` on cmux.cloud.

## Sessions and sockets

The default socket path is:

```text
$TMPDIR/cmux-tui-<uid>/<session>.sock
```

The usual default is `$XDG_RUNTIME_DIR/cmux-tui-<uid>/main.sock` when `XDG_RUNTIME_DIR` is set, then `$TMPDIR/cmux-tui-<uid>/main.sock`, then `/tmp/cmux-tui-<uid>/main.sock`. `--session <name>` changes the final file name. `--socket <path>` bypasses the session-derived path. Server-started child processes receive both `CMUX_TUI_SOCKET` and legacy `CMUX_MUX_SOCKET` with the socket path.

## Isolated products on top of cmux-tui

A program that builds its own product on cmux-tui, such as an agent orchestrator or a test harness, must own a dedicated session. It must not share `main` or a person's interactive session. The session is the isolation unit: each session has its own control socket, workspace tree, and durable state subtree, so `daemon stop`, `session reset-state`, or a crash in one session never touches another.

```bash
cmux daemon start --session <product>-<instance> --headless
cmux --session <product>-<instance> workspace create --name task-1
cmux daemon stop --session <product>-<instance>
```

Put the product name and an instance discriminator in the session name, for example `firstmate-a1b2c3`. Two installations of one product then coexist on one machine without cross-matching each other's workspaces. Address every call with `--session <name>` or the exact `--socket` path, and store the typed resource IDs a mutation returns instead of resolving by display name later.

The default config path is shared with the person's own cmux-tui and can enable a machine provider or key remaps the product does not expect. Point `CMUX_TUI_CONFIG` at a product-owned config file. Sessions already keep separate state subtrees under the platform state directory; pass `--state <path>` only when the product must keep its state out of the shared root entirely.

## Platforms and XDG

cmux-tui supports macOS and Linux; Windows support via ConPTY is planned for phase 2. On Linux, use the signed installer for a per-user binary, or add `--system` to install the exact signed `.deb` or `.rpm` through the package manager. See the [Linux package notes](../README.md#linux-packages) for the release and repository details. The TUI config path resolves `CMUX_TUI_CONFIG`, then legacy `CMUX_MUX_CONFIG`, then `$XDG_CONFIG_HOME/cmux/cmux-tui.json` or `~/.config/cmux/cmux-tui.json`. Existing `mux.json` files remain supported and are used when `cmux-tui.json` is absent.

Browser tabs attach to a live cmux-browser provider. cmux-tui does not launch Chrome or manage browser profiles; `browser.cdp_url` is a development-only override.

## Development flow

Run tests from `cmux-tui/`.

```bash
cargo test
```

Run the smoke scripts against a built binary. Set `CMUX_TUI_BIN` to test a non-default binary.

```bash
cargo build -p cmux-tui
python3 scripts/smoke-tui.py
python3 scripts/smoke-attach.py
```

This checkout does not contain `scripts/mux-dev.sh`; use the cargo and smoke commands above for the TUI flow.
