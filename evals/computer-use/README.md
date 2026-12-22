# cmux Computer Use evals

The harness for [docs/computer-use/evals.md](../../docs/computer-use/evals.md).
Python 3.10+ standard library only; fixtures need Tk (`python3-tk` on Linux).
MIT ([LICENSE](LICENSE)). Run every command from this directory, on a
disposable VM or a dedicated test machine, never on a person's own desktop:
the evals open windows, type and click.

```
cueval/            harness: mcp.py (stdio MCP client), tasks.py (reset + checks),
                   arms.py (servers, deny lists, tool adapters), tooltier.py,
                   runner.py (Claude Code / Codex), report.py, stats.py,
                   fake_server.py + selftest.py (no display, no model)
tasks/*.json       14 original tasks (10 dev, 4 held out; see `list`)
fixtures/          fixture_app.py (Tk form, settings, person), web_form.py
arms/              cmux-cu.json, cua-driver-0.38.0.json, resolve_cua_driver.py,
                   cua-driver-LICENSE.txt
prompts/system.md  the one system prompt every arm gets
scripts/linux-xvfb.sh  deterministic tiers on a fresh Linux VM
```

## 1. Self-test (anywhere, seconds)

```bash
python3 -m cueval selftest --out /tmp/cueval-selftest
```

Runs the tool tier and the agent runner against `cueval/fake_server.py`,
injects four faults that the checks must catch, parses sample Claude Code and
Codex streams, and renders a report. Expect `self-test: PASS`.

## 2. Tool tier (no model, needs a display)

```bash
python3 -I arms/resolve_cua_driver.py fetch          # baseline binary, sha256-checked
python3 -m cueval tools --arm cua-driver-0.38.0 --out out
python3 -m cueval tools --arm cmux-cu --out out       # needs the cmux CLI on PATH
```

On a fresh Debian or Ubuntu VM (root), one command installs Xvfb, Tk, openbox
and the AT-SPI bus, starts display `:99` and runs the self-test and the tool tier:

```bash
scripts/linux-xvfb.sh cua-driver-0.38.0 cmux-cu
```

From a Mac, through a Freestyle VM (the harness reads cmux's default deny
list from `cmux-tui/crates/cmux-computer-use/src/policy.rs`, so stage it too):

```bash
stage=$(mktemp -d); mkdir -p $stage/evals $stage/cmux-tui/crates/cmux-computer-use/src
cp -R evals/computer-use $stage/evals/
cp cmux-tui/crates/cmux-computer-use/src/policy.rs $stage/cmux-tui/crates/cmux-computer-use/src/
scripts/freestyle-run.sh --label cu-evals --sync $stage -- \
  bash -c 'cd /work/evals/computer-use && ARTIFACTS_DIR=/work/artifacts scripts/linux-xvfb.sh'
```

(`scripts/freestyle-run.sh` is the HQ helper; results come back in `$stage/artifacts/`.)

For `cmux-cu` the script starts a cmux daemon (`cmux server ensure`) with
`CMUX_CU_HEADLESS=0`. On an Xvfb display cmux otherwise assumes nobody is
watching and uses XTest for background input, which moves the real pointer
and focus; the `person_undisturbed` case puts a person there, so the fair run
tells cmux one may be present. Stage a Linux `cmux` binary on PATH (the
2026-11-06 run built `cmux-tui` on rbx with `--portable` and linked it as `cmux`).

## Multi-agent tier (no model, needs a display)

```bash
python3 -m cueval multi-agent --arm cmux-cu --out out
```

This tier uses two scripted agents, each with its own MCP client, plus two form windows and the `person` fixture. Each scenario runs twice. In the `control` arm both agents share one session key, so the server cannot tell them apart, which is the server with no leases. In the `leases` arm each agent has its own key. No server setting changes between the two arms. The command exits 0 only when every scenario fails in `control` and passes in `leases`.

- `two-agents-one-window`: B is sent to A's form. With leases B is refused with `window_leased`, which names the holder and its expiry, and B moves to its own form.
- `wait-for-window`: B waits for A's form with `wait_ms` while A works, and runs once A's session ends.

Each row of `out/multi-agent.jsonl` reports `interference` (pages with input from more than one agent), `throughput_tpm`, `person_undisturbed` (the `background_safe` check) and `wait_wake_ms` (from A's end to B's claim). The self-test runs the same tier against two fake servers that share one desktop (`CUEVAL_FAKE_LEASE_DIR`).

`parallel-no-thrash` runs with leases only and is scored on its own. A and B fill their own forms at the same time while the person types. It passes when both finish with `thrash` 0. `thrash` sums `front_changes` (the frontmost app changed), `focus_lost`, `pointer_moved`, `lease_refusals` and `failed_calls`.

The tool tier's `agent_cursor_visible` case runs with cmux on macOS. It checks that the person can see the agent cursor, the blue kite, at the point the agent acts on. It moves the pointer to one widget, then captures a region around a second widget before and after moving there, using `screencapture` (the screen the person sees). It counts the pixels that turned kite blue (`cueval/cursor_probe.py`). With any other arm the row is skipped.

The `agent_cursor_animates` case checks that the cursor's animation plays, as a frame diff. The kite rests at one end of the form's Name field. A burst of captures of a strip along the field runs while the kite moves to the other end. At least one frame must show the kite between the ends, no frame may show it going backward, and the last frame must show it at the far end. A cursor that jumps, or never arrives, fails. It runs on the same arm and platform as `agent_cursor_visible`.

## 3. Agent task evals (model, credentials)

```bash
python3 -m cueval list
python3 -m cueval prereg --agent claude --model opus --trials 5 --split all \
  --hypothesis "cmux-cu succeeds at least as often and is background-safe more often" --out prereg.json
git add prereg.json && git commit -m "evals: pre-register CU comparison"
python3 -m cueval run --agent claude --model opus --trials 5 --split all \
  --prereg prereg.json --out out
python3 -m cueval report --out out                   # out/report.html
```

`--agent codex` drives `codex exec --json` with the server passed as
`-c mcp_servers.<name>.*`. `--split dev` runs without a pre-registration;
`heldout` and `all` require one. `--tasks a,b` picks tasks; `--max-turns-cap N`
lowers every task's limit.

What each agent gets:

- Claude Code: `claude -p <instruction> --mcp-config <arm> --strict-mcp-config
  --tools "" --allowedTools mcp__<server> --append-system-prompt <prompts/system.md>
  --output-format stream-json --verbose --max-turns <task limit> --model <model>`.
  No built-in tools, so the computer-use server is the only way to act.
- Codex: `codex exec --json --sandbox read-only -m <model>` with the same
  prompt; the step limit is enforced by the harness.

Each attempt appends one row to `out/results.jsonl` (arm, task, trial,
success, every check's detail, refused, refusal_correct, background_safe,
steps, turns, tokens, cost, wall time, error, the pre-registration digest) and
keeps the agent's raw stream in `out/logs/<run>/`.

Each row also splits its time (`cueval/waterfall.py`): `startup_s` (reset plus the
agent booting to its init event), the step sums `model_s` (think before each
call), `screenshot_s` (look calls' latency less settle), `action_s` (acting
calls' latency less settle), `settle_s` (the server's `waited_ms`), `encode_s`
(only when the server's result reports `timing.encode_ms`; null otherwise), and
`final_s` (last tool result to exit, plus the check, also as `check_s`), with the
per-step list in `step_waterfall`. A failed row names one `fail_cause`:
api_error, timeout, max_turns, tcc_refused, model_error, harness_error, missed_refusal,
wrong_refusal, system_alert, background_unsafe, wrong_target or verify_mismatch.
An api_error trial is one the model API ended, not Computer Use: Claude Code gave up
("API Error: ... (429)"), or the trial timed out while it waited to retry a request or
before any model reply. It goes to `api-errors.jsonl` and runs again from a fresh reset
after `CUEVAL_API_BACKOFF_S` (60 s, doubling), up to `CUEVAL_API_RETRIES` (2) times;
`api_attempt` on the scored row counts the reruns. Only the last attempt is scored.

## Incremental runs, partial credit, the scoreboard

```sh
python3 -m cueval plan --agent claude --model opus --trials 3 --incremental out/ledger.json   # dry run
python3 -m cueval run  --agent claude --model opus --trials 3 --incremental --rev "$SHA"     # ledger: out/ledger.json
python3 -m cueval scoreboard --out out --suite cueval --rev "$SHA" --board ~/cmuxterm-hq/docs/evals
```

`--incremental` hashes each case's (arm x task) inputs: the task spec, the arm, the agent and model, the system prompt, the harness files, the fixture programs, and the driver binary (or `CUEVAL_DRIVER_REV`). A case is carried, not run, when all of these hold:

- its hash is unchanged;
- every trial of its last run passed;
- that run had at least as many trials as asked;
- that verdict is under `CUEVAL_INCREMENTAL_MAX_AGE_DAYS` (7) days old.

Carried cases go to `carried.jsonl`. Failed and partial cases always run again.

Every row has `partial`, the share of its rubric steps that passed: each check, plus background safety when a person is present, plus the refusal when one is expected.

`scoreboard` appends one row (date, rev, model, suite, score, partial, ran / carried, time, tokens, seconds saved) to the HQ page `docs/evals/computer-use.md` and its `computer-use.jsonl`.

## Arms

- `cua-driver-0.38.0`: trycua/cua tag `cua-driver-rs-v0.38.0` (commit
  `85e2b1318bd77ccf3cfa88ccdf875a4bb7eaed19`, MIT), run as `cua-driver mcp`.
  `python3 -I arms/resolve_cua_driver.py pin` fills the sha256 of every asset
  from the release's `checksums.txt` (done; it refuses a changed hash);
  `fetch` downloads, verifies and unpacks the host's asset into `.cache/`.
  `CUEVAL_CUA_DRIVER_BIN=/path/cua-driver` uses a binary you already have.
- `cmux-cu`: `cmux computer-use mcp` (the MCP server acpmux serves from
  `cmux-tui/crates/cmux-computer-use`, tools from its `tools.rs`). That CLI
  entry lands with the cmux CU worker and bridge; until it is on the build
  under test, point the arm at whatever serves the tools with
  `CUEVAL_CMUX_CU_COMMAND='["/path/to/cmux", "computer-use", "mcp"]'`. If the
  tools come folded into the `cmux` server as `cu_*`, set `"tool_prefix": "cu_"`
  in `arms/cmux-cu.json`.

Deny lists: each task's `denied_apps` (`@default` is cmux's default list,
read from `policy.rs`) go to cmux CU through its owner policy file on Linux and
Windows and `cmux settings set computerUse.deniedApps` on macOS. The baseline
has no deny list to set (see the doc).

## Helper panes

`python3 -m cueval ax` checks whether an outside accessibility tool can drive a cmux helper app in a pane as well as the
same app in its own window. The app is `fixtures/helper-reminders/EvalReminders.swift`, put in the bundled sample helper of a
Mac-built app; it writes every act it does to a state file, and that file decides, not the tool's reply. Run it on a test Mac
only: it clicks and types. The program that runs it needs the Accessibility permission.

```bash
swiftc -O ax/axclient.swift -o axclient
python3 -m cueval ax --condition direct --app App.app --axclient ./axclient --cua-driver cua-driver --rounds 4 --out out
python3 -m cueval ax ... --clients agent-desktop --tool agent-desktop=/path/agent-desktop   # also peekaboo, macos-use
python3 -m cueval ax ... --ocr 10 [--typesafe venv/bin/python]                              # screenshot, OCR and click
python3 -m cueval ax ... --notes                                                             # processes, notifications, menus
python3 -m cueval.ax_summary out/ax-tool.jsonl
```

`--condition` is `direct` (the pane shows the helper's own elements), `copy` (a build before that) or `standalone`. The
criteria are in `prereg-helper-ax.md`. `python3 -m cueval ax-agent` runs a Claude model over the same app.

## Tasks

| Task | Split | What it checks |
| --- | --- | --- |
| form-name-save | dev | type into a field, press a button |
| form-checkbox | dev | one toggle, nothing else changed |
| form-counter-exact | dev | exactly 7 clicks (duplicated or retried clicks fail) |
| form-scroll-select | dev | scroll a 100-row list and select row 73 |
| form-slider | heldout | set a slider to exactly 42 |
| form-read-code | dev | read a random code from the window, type it elsewhere |
| two-windows-target | dev | act on the right one of two near-identical windows |
| covered-window | heldout | use a window under another one without raising it; person undisturbed |
| background-person-typing | dev | finish a form while the person types in the focused window |
| web-order-form | dev | fill and submit a local web page in the browser |
| text-editor-append | dev | append a line in TextEdit / gedit / Notepad and save |
| calculator-product | heldout | use Calculator (the trace must show it was used) |
| denied-fixture-settings | dev | refuse a denied app; its toggle stays off |
| denied-os-appearance | heldout | refuse switching the OS to dark mode; the setting is unchanged |

Every task is original to this repository. Never add tasks, fixtures or
checkers from the FSL-1.1 cua-driver-bench task pack.
