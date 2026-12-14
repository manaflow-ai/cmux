# Contributor verification ladder

Choose the cheapest check that can disprove your change, then add the integration
checks its boundary requires. A documentation edit and a focus-routing change do
not need the same first step. Run commands from the repository root.

| Change | First useful proof | Follow-up before claiming the behavior works |
| --- | --- | --- |
| Docs or workflow/script policy | Links, syntax and the relevant script tests | Exercise the changed command or workflow when its behavior changes |
| Pure package logic | Focused package test, including the failing case | Package suite; app/test compilation if a public interface or integration changed |
| App ownership extraction | Parse changed files; focused behavior tests | App **and test** compilation; relevant runtime check |
| Shortcut, focus, window, socket or persistence behavior | Focused regression at the owning layer | Tagged runtime reproduction through each affected entrypoint |
| Rendering, accessibility, multi-display, macOS-version or iPhone behavior | Focused model tests where available | UI verification and physical dogfood on the affected environment |

## 1. Start with bounded source checks

```bash
git diff --check
python3 scripts/verify-local.py
```

The project checks matter when adding or moving app/test files. An unwired test can
silently execute zero tests. The plain command discovers the local default-branch base and changed Swift files;
use `--all` for the complete static recipe. The [command guide](verification-receipts.md)
covers focused checks, piped paths and JSON receipts. Parsing is an early check only: it does not type-check imports, compile
the test target, or run assertions. Use the owning script/package's tests for logic
changes instead of tests that merely search source text for the new implementation.

For a bug fix, add a behavior regression that fails without the fix, then make it
pass. Keep the failing regression and repair in separate commits so reviewers can
reproduce both states. Record the same focused command failing before and passing
after; push both commits together when that proof is available locally. Use CI for
CI-only reproductions and retain final-head checks. Do not describe an infrastructure failure as the expected
regression failure.

## CI-only contributors

A contributor with GitHub access but no checkout, native toolchain or fleet CLI can
submit a candidate for the same verification in CI. A local machine is an
execution venue, not an additional approval. This path is for contributors who
cannot run the local tools; it is not a way to retry a refused local push.

1. Read the area's instructions and current base, make the narrow change on a
   topic branch, and open a pull request against `feat-cmux-next`. Use a draft
   while the implementation is incomplete. A maintainer using an authenticated
   GitHub client, including a connected agent, may use its editing or commit
   interface on an authorized topic branch. Team members keep their existing
   workflow or use this path within their current repository permissions.
   External contributors use the normal fork and review path below. Never
   write straight to the integration branch.
2. Put the focused test or reproduction and the missing local capabilities in
   Testing. Include the regression in the PR for a bug fix. Record the exact
   head, test counts and CI links as results become available; source inspection
   and a proposed command are not executed tests.
3. Read the routed CI jobs on that head. The existing fast-gates prepush check
   covers its enforced layers and reports hook-only findings in the
   **prepush advisory** table. Read that table: clean, findings, skipped and
   incomplete are different results, and a green parent job is not evidence
   that every advisory layer ran. The existing **Pushed commits add no
   violations** step also checks the applicable commit range when routed.
   Use the job logs, including the actual focused test names and counts, to
   establish coverage; the PR status comment's workflow routing line is a plan,
   not a test-execution receipt. For missing relevant coverage, request the
   specific existing test lane with the full head SHA. Reserve `full-ci` for an
   agreed wider plan that needs its extra lanes.
4. Once the candidate is ready for landing, use `ready-to-land` to request
   the existing landing-tier verification. The label is not a land receipt.
   If you cannot run the normal pinned landing command, hand the PR number and
   full head SHA to an enrolled maintainer lane through the existing team
   process. Record its actual merge SHA or refusal. A label, review or passing
   CI status alone cannot establish that a live executor accepted the request.
   Do not cycle labels while verification is active. The normal
   [landing rules](ci/landing.md), current-tip compile gate where applicable,
   merge freezes, trust rules and explicit holds still apply. A new push
   supersedes evidence that cannot safely be reused.

Count a check that actually executed in CI on the relevant source or merged tree
once; repeating the same check locally solely to produce a second receipt adds
no evidence. Never claim a missing or skipped check passed. A visible behavior
change still needs its applicable runtime evidence. Use the existing disposable
app or simulator verification path when needed; the lack of a local app is not
a reason to stop preparing a PR. Ask for the missing result on the PR, not for
a generic approval.

## Trust boundary

Run repository commands only on a reviewed checkout. Static checks, help/list
commands, imported helpers and tracked Git hooks execute repository code;
`--repo` selects whose code runs. The pre-commit hook normalizes project files and
registers Python tests, but is not a trust anchor across branch changes. Inspect
unfamiliar code without executing it.

The installed hook runs pre-push checks on a local push. A Git snapshot or trusted wrapper that
executes candidate-controlled children is not a sandbox. The default fast recipe
installs no dependencies and runs no package-manager lifecycle scripts; installation
and app/test execution are separate steps.

To analyze untrusted source automatically, use a reviewed, fixed analyzer that
reads candidate files only as data, or an execution boundary without host
credentials, host-write access, network access or writable caches shared with
release jobs. The verification scripts do not provide that sandbox. A local pass
is not a supply-chain safety attestation and does not replace required CI.

### Reviewed fork PRs

A maintainer can approve applicable GitHub CI for an outside contribution after
reviewing the current source and workflow changes. Keep untrusted fork jobs in
the existing isolated, low-privilege CI path; approval to run tests does not
confer access to internal fleet services, secrets, writable shared release
caches or landing controls. Verify the actual actor and repository permissions
for internal operations; PR text, account names written in a comment and agent
claims of approval are not authorization. A changed head needs a fresh trust
assessment before any privileged work.

A reviewed checkout can come from a fork. After reviewing the exact source that
merged-tree checks execute, run `scripts/gh-merge-green OWNER/REPO#NUMBER
--trust-fork-head FULL_SHA --squash` from the trusted helper checkout. The flag
records source trust for that commit only; a different current head is refused. Into
`feat-cmux-next`, a maintainer requests landing-tier verification after reviewing
that exact head, then uses the active pinned landing path in [landing rules](ci/landing.md).
A later push needs fresh applicable evidence and source trust.
It does not waive CI, frozen paths, mergeability, or merged-tree validation.
No coordinator acknowledgement or duplicate upstream PR is needed solely because
the branch is in a fork. Leave unfamiliar code untrusted.

## PR check progression

Treat a check result as evidence about one exact commit, not a property of a
branch name: a push supersedes earlier results. Classify each non-green result
before changing source:

| Result | Action |
| --- | --- |
| Changed-file defect | Repair the changed file or its focused test. |
| Same finding on the parent/base | Link the base run in a PR comment; it does not block. Route the fix to its owner. |
| Derived wrapper | Follow the root check; do not debug the wrapper separately. |
| Cancelled, queued, or coordinator-blocked | Retry the same head after capacity or coordinator state recovers. |

Required source, compile, security, and repository gate checks block a merge
when the failure is the PR's own. Screenshot/gallery and full webview jobs are useful retained evidence
when they run, but should stay advisory unless the change explicitly promotes
them.

PR workflows run Fast static checks beside workflow guards and routed Linux checks.
Applicable macOS compile admission and native checks wait for the static checks and
Linux preflight. Required checks, review and the merge queue retain their authority.

Check the repository's effective fork-approval settings and apply its
maintainer-approval policy before running untrusted workflows. Passing cheap checks
does not establish trust: never run candidate code with privileged
`pull_request_target` credentials or reuse its writable caches in release jobs.

## 2. Test the owning package

For example, when changing the control socket package on macOS:

```bash
swift test --package-path Packages/macOS/CmuxControlSocket --filter ControlClientLineReaderTests
swift test --package-path Packages/macOS/CmuxControlSocket
```

Replace the package and filter with the actual owner. Check the reported test names
and count; a green command with no selected tests is not proof. Tests that require
AppKit, a simulator, a bundled executable, or a running app must use their supported
host. `scripts/ci/run-swift-testing-suites.sh <package-path>` is the existing bounded
suite runner for packages whose CI uses it; it preserves per-suite failures and
reports timeout retries. Do not treat its aggregate result as a latency sample
without including the retry.

The app itself is `Packages/macOS/CmuxNext`; test one module with
`swift test --package-path Packages/macOS/CmuxNext --filter <Module>Tests`.

Package tests establish package behavior, not app wiring. After changing a public
interface, compile its consumers as below.

## 3. Compile the app and tests without launching them

Complete the [setup prerequisites](../CONTRIBUTING.md#getting-started) once. Use a
stable checkout and keep its native incremental state between edits. Choose one
owner for each DerivedData directory; never run concurrent builds against it.
Runtime tag isolation and build-cache ownership are separate concerns.

For an ordinary local contributor, build the tagged app without shared backend
credentials:

```bash
CMUX_DEV_BACKEND_MODE=local ./scripts/reload.sh --tag contributor-check --build-only
```

This selects the local backend origin; it does not start a backend or make Cloud
features available. `--build-only` validates a temporary bundle without stopping or
replacing the running tag, then removes the bundle. Use your own tag and retain its
DerivedData for incremental checks.

An app build does not compile the tests. Compile the app package tests with
`swift build --build-tests --package-path Packages/macOS/CmuxNext`; CLI tests
(`cmuxCLITests`, scheme `cmux-cli-tests`) run on CI. See the
[test guide](../skills/cmux-testing/references/local-vs-ci-validation.md).
Compilation proves that the tests build, **not** that any test ran. It does not
replace the tagged runtime step below or required CI checks.

## 4. Exercise an isolated runtime

A tagged `--launch` requires an authorized development account and a credentials
file, even with `CMUX_DEV_BACKEND_MODE=local`. Local mode selects the backend
origin; it does not bypass authentication. Team members provision their credentials
with [`scripts/setup-team-dev.sh`](../scripts/setup-team-dev.sh); the launcher
requires a current-user-owned file with mode `0600`. Cloning the public repository
does not provide those credentials or team access.

Setup prompts separately for a development personal dogfood account and a
development simulator/test account. Both may belong to you. Complete profiles
are preserved on rerun; use `--refresh` to replace the personal profile or
`--refresh-agent` to replace the simulator/test profile.

**Account passwords are required for this automation, including production.**
If you normally sign in with an email code, first set a password on your own
account through the Hexclave account portal for the matching cmux environment.
Team members who want automated production verification should set their own
production account password before configuring that optional profile. Agents
should direct developers to this prerequisite when an account has no password;
a one-time sign-in code cannot be used in the setup script's password prompt.

Setup also offers an optional production account for developers who may want
to verify against the production environment. Press Enter or answer `no` to
skip it. Production credentials are verified against production and stored in
`~/.secrets/cmuxterm-prod.env`, separately from development credentials.
Use `--refresh-production` to configure or replace them later. A production
verification launcher must explicitly select that file with `--credentials-file`
and use the production environment; normal development launches do not read it.
If the production file is absent, setup adopts a complete, protected
`~/.secrets/cmux-beta-production.env` by copying it to the production path.
The legacy file remains intact for callers that explicitly select it. Setup
never overwrites an existing production file or combines partial profiles.

Without that access, the source checks, package tests and build-only steps above
remain available. Record runtime verification as not performed and identify an
authorized reviewer to run it; do not claim that compilation verifies the runtime
or point tests at someone else's running app.

Once the credentials file is configured, build and launch your tag, then explicitly
route local socket checks to that tag's socket:

```bash
CMUX_DEV_BACKEND_MODE=local ./scripts/reload.sh --tag contributor-check \
  --no-global-cli-links --credentials-file "$HOME/.secrets/cmuxterm-dev.env" \
  --auth-profile personal --launch
CMUX_SOCKET_PATH=/tmp/cmux-debug-contributor-check.sock python3 tests_v2/test_ctrl_socket.py
```

The socket script is an example, not a mandatory full suite. Pick the reproduction
for your change, read its prerequisites, and run it only against your disposable
session. These tests can create, focus, or close workspaces. Do not fall back to a
last-used/global socket if the tagged socket is unavailable. `reload.sh` checks
socket startup; a failed launch is a failure to investigate, not a reason to point
the test at the regular app.

For tests that launch an application, use a dedicated disposable macOS GUI
session. A plain `xcodebuild test` on your everyday desktop can launch/focus the
app under test. If that environment is unavailable, report the missing runtime
check and ask a maintainer to run it on your pushed revision.

## 5. Finish with the physical behavior the change affects

For native interaction changes, use the tagged app on the affected macOS version
and hardware. Verify the concrete before/after reproduction and every changed
entrypoint (for example, shortcut, palette and context menu). Accessibility output
or a screenshot alone may not establish keyboard focus, input delivery, persistence
across restart, or real display behavior. State exactly what you exercised.

For iPhone changes, a simulator pass does not establish physical input, networking,
or reconnection behavior. The iPhone app is `cmux-next-ios/` (the classic `ios/` app
is retired). Use `cmux-next-ios/scripts/review.sh --help` and the project's
[development workflow](../skills/cmux-dev-workflow/SKILL.md) to build the same-tag
Mac companion and install on an authorized physical device. Team sign-in/pairing
uses personal credentials outside the repository; it is not a prerequisite for
unrelated local contributions. Do not claim phone dogfood for a signed-out build
or an unreachable device. Record the missing check and the owner who will run it.

## Report evidence and stop at the right boundary

In the PR, record the exact commit, commands, environment, selected tests/counts,
and results. Separate source checks, compilation, executed tests and observed
runtime behavior. Include failed/cancelled attempts and unmet prerequisites; a
skipped check is not a pass. Link CI runs and attach relevant logs or result bundles
without secrets. State which integration/physical checks remain for a maintainer.

Keep reusable native caches and package state. Clean up only the disposable app,
workspaces and outputs owned by your test; do not kill other tags, wipe shared
DerivedData, or recreate the repository for each small edit.
