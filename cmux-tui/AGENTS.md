# cmux-tui agent instructions

To verify on hosted runners, commit and push the exact branch head to manaflow-ai/cmux, then use the hosted entry point from the repository root:

```bash
./scripts/verify-cmux-tui-hosted.sh --filter <rust-test-name>
./scripts/verify-cmux-tui-hosted.sh --full
```

Use `--filter` during focused development. It accepts one Rust test-name substring and runs the matching tests on hosted Linux and macOS. A host where the filter selects no test (a Linux-only or macOS-only test) passes with a notice; the run fails when neither host selects a test. The reserved `chatmux_relay` (or `chatmux-relay`) selector runs the complete `chatmux-relay` package because Cargo test names do not include package names. Use `--full` for the merge gate. Full mode runs the complete Linux and macOS suites, package builds, and a Windows-hosted binary execution check.

The script rejects dirty or unpushed work, verifies the exact commit in every hosted job, waits for completion, prints failed logs, and downloads the macOS arm64 TUI and userland agent detector to `cmux-tui/target/hosted/<commit>/cmux-tui` and `cmux-tui/target/hosted/<commit>/cmux-agent-screen-detection`. Running those downloaded binaries on the Mac is allowed. When the wait ends (`CMUX_TUI_HOSTED_TIMEOUT_SECONDS`, default 7200) before the run is done, the script does not cancel the run: it prints the run URL and exits with status 3. Wait on that run; do not start a second one. The script keeps one open run per commit, mode and filter: when a cmux-tui run for the same commit, mode and filter is still open (queued, in progress or waiting), it does not dispatch, prints that run's id and URL, and exits with status 4. Wait on that run. When gh cannot read the run's state (`CMUX_TUI_HOSTED_UNREADABLE_READS`, default 3, failed reads in a row), the script stops waiting instead of taking the failure as "not done yet": it prints gh's error and the run URL, does not cancel the run, and exits with status 5. Ctrl-C or `--cancel-on-timeout` cancels the hosted run.

`rust-toolchain.toml` is the single Rust toolchain source for hosted TUI tests, package builds, and live conformance. Change that file instead of adding a workflow-specific Rust version.

## A crate change also builds the workspaces that use it by path

`cmux-next-ios/rust` (the iPhone app's Rust), `cmux-tui/crates/cmux-app-ffi` and `cmux-tui/crates/cmux-rd-host` are
Cargo workspaces of their own that build cmux-tui crates by path, so `cargo check` in `cmux-tui` never compiles
them. A pub field you add to a struct they build breaks their literals of it, and a dependency you bump leaves their
`Cargo.lock` stale. 11-22 to 11-29 that broke four iPhone TestFlight archives (#65536 `Hint`, #59215 `RacePolicy`).
- A pub struct another workspace builds is `#[non_exhaustive]` with a constructor (`RacePolicy::new`,
  `Hint::default()`); keep it that way, and give a new one the same when you make it public to them.
- A pull request that changes a crate `cmux-next-ios/rust` compiles runs `ios-link-ffi-linux.yml`, which
  `cargo check`s that workspace. To see it before you push: `cd cmux-next-ios/rust && cargo check --workspace
  --all-targets --locked` (under a minute warm).

## A fix names its port to the other branch

A fix under cmux-tui/ that lands on main or on feat-cmux-next names, in its PR body, the PR that ports it to the other branch, or says 'No port: <why>'; the review subagent refuses a daemon fix without that line.

## Before the first push: the panic ratchet

The pre-push gate does not run clippy, so a slice index, `unwrap` or similar new hit first shows up as a red CI check, and fixing it adds a late commit. That late commit is the most common reason a cmux-tui PR is not ready within an hour of its first commit. Commit your change, then run what CI runs from the repository root before the first push:

```bash
python3 .github/scripts/cmux-tui-clippy-changed.py \
  --base "$(git merge-base HEAD origin/feat-cmux-next)" \
  --panic-ratchet "$(mktemp)"
```

The command checks only committed changes (base..HEAD). It runs the panic ratchet (`scripts/cmux-next/rust_panic_ratchet.py`) on each changed crate and then clippy on those crates and their dependents. A ratchet hit (exit 1, `rust-panic-ratchet: RED`) fails CI: fix it with a typed error, or put a reviewed `#[allow(clippy::<lint>, reason = "...")]` on the smallest item that needs it, and never raise the baseline. Other clippy lints show up as warnings and never fail CI. Fix the ones in your diff now anyway, because the PR autofix job would otherwise push a commit later. For one crate, a cold run takes about 2 to 3 minutes (139 s for the ratchet and 63 s for clippy on a 16-core Linux lane, measured on cmux-braid-carrier).

## Daemon edits: swap the running daemon

To try a daemon edit (`crates/cmux-tui-core`, `crates/cmux-tui`, `crates/acpmux`) on a running session,
swap the daemon for the new build. Don't end its terminals or kill it. Run the new build's own CLI:

```bash
<new build>/cmux-tui --session <name> server restart   # same as `cmux daemon restart`
<new build>/cmux-tui-acpmux daemon restart             # agent sessions
```

`server restart` stops the session's daemon the way an update hands it off, waits for it to exit,
and starts the daemon of the binary you ran. That daemon adopts every terminal: the same shells,
their scrollback and their input. `acpmux daemon restart` does the same for agent sessions, which
keep their conversation. On a Mac, the new build is the binary `verify-cmux-tui-hosted.sh` downloads
to `cmux-tui/target/hosted/<commit>/` (above). A tagged app's session is `cmux-app-<tag>`. The app
hands its session back to the daemon bundled in it on its next launch, unless that bundle carries
your build (`CMUX_NEXT_TUI_BIN=<path> scripts/reload.sh --tag <tag>`). To see a daemon change in the app,
`cmux app try .` swaps it into a copy of the NIGHTLY with no app build.
`scripts/cmux-next/daemon-swap-check.py --old A --new B` checks a swap between two builds end to end.

## Settings in the CLI and MCP

`cmux settings` and the MCP `settings_*` tools work for every key in the embedded settings schema
(`schemas/settings/settings-schema.json`), so every app setting reaches them. Keep it that way: a change to a setting's kind, validation or value shape lands in
`crates/cmux-config/src/schema/` in the same change, and no setting gets a CLI-only or MCP-only path. See
"Settings on every surface" in the [root CLAUDE.md](../CLAUDE.md#settings-on-every-surface).

## Blacksmith Testbox

The Testbox gives maintainers with Blacksmith access a remote Linux box for cmux-tui Rust
and Zig builds: warm your own box before the build. The workflows, `scripts/blacksmith-*.sh`, and
the `tests/test_testbox_*` guards live here. Team members start and stop boxes with the maintainer
tooling in the private repo.

Outside contributors cannot dispatch the hosted verification from a fork. Run focused `cargo test`
inside `cmux-tui/` locally (needs the Zig that `ghostty-next/build.zig.zon` sets as `minimum_zig_version`, and `git submodule update --init ghostty ghostty-next`; see
`cmux-tui/README.md`) and say so in the PR; a maintainer runs the hosted verification on it.

## Running Cloud machines

Every cmux Cloud machine runs this daemon, and it is upgraded in place under the machine's original supervisor and next to terminal hosts from older builds. Before changing the daemon's command line or environment, the terminal-host protocol, SIGTERM handling, or on-disk journal/registry schema, read [docs/cloud-guest-upgrades.md](../docs/cloud-guest-upgrades.md): the daemon must start with the existing argv, adopt hosts of every build still running, keep hosts alive on SIGTERM, and open every older schema.
