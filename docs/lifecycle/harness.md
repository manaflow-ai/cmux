# Lifecycle flow: coding-agent harnesses (install to uninstall)

Part 1 of the lifecycle-flows audit. Leo (2026-11-30 02:12Z): "there's prob a lot more lifecycle flows we need to
audit and just have down pat for everybody".

The harnesses covered are Claude Code, Codex, OpenCode, Gemini CLI, Antigravity (`agy`) and pi. The install flow is
owned by cherry-chi-1/antigravity-install-flow (cmux#70048 and follow-ups). This page reuses its resolver and covers
the steps it does not.

## The path

| # | Step | What it should look like | Code |
|---|------|--------------------------|------|
| 1 | Install | One Install action per harness that runs the vendor's own installer, with progress shown, a bounded run, and the manual page when it fails | `acpmux harness install` (`harness_install.rs`), picker `quickModelMenuModel.ts` |
| 2 | Detect | A CLI on PATH or in its installer's directory shows as installed with no relaunch; a missing one shows Install, not an error | `config/discover.rs`, `config/launchers.rs`, `harness_health/probe.rs` |
| 3 | Sign in | One action opens the vendor's sign-in; the picker turns signed in without a relaunch | `agent_login.rs`, `agent_credentials.rs` |
| 4 | Switch account | Signing in as someone else takes effect for new turns; no pooled session keeps the old account | `agent_login.rs`, `hub/pool/auth.rs` |
| 5 | Token expiry | An expired or revoked credential shows "sign in again" with one action; the turn retries after sign-in; no spare keeps failing | `hub/session_auth.rs`, `hub/pool/auth.rs` |
| 6 | Upgrade | A newer release is detected and offered; new sessions use the new binary; running turns are not cut | `harness_health/{latest,update_plan,update_prepare}.rs` |
| 7 | Uninstall | A CLI removed while the app runs goes back to Install; no spawn loop and no stale entry | `harness_health/inventory*.rs`, `config/discover.rs` |

## Matrix

Status per harness and step. `ok` = walked and fine, `bug` = PR linked, `gap` = no path exists yet, `?` = not walked.

| Step | Claude | Codex | OpenCode | Gemini CLI | Antigravity | pi |
|------|--------|-------|----------|------------|-------------|----|
| Install | ? | ? | gap: no installer in `harness install` | gap: no installer | ? | gap: no installer |
| Detect | ? | ? | ? | ? | ? | ? |
| Sign in | ? | ? | ? | ? | ? | ? |
| Switch account | ? | ? | ? | ? | ? | ? |
| Token expiry | ? | ? | ? | ? | ? | ? |
| Upgrade | ? | ? | ? | ? | ? | ? |
| Uninstall | ? | ? | ? | ? | ? | ? |

## Walk on both profiles

- Fresh profile: `cmux app try` on a fleet Mac with an empty profile, then every step above for each harness.
- Existing profile: the same, starting from a profile with every harness installed and signed in.

| Step | Harness | Fresh | Existing | Finding | Screenshot | PR |
|------|---------|-------|----------|---------|------------|----|
| (walk pending) | | | | | | |

## Journey test

Pending: a test that drives install, detect, sign in, expiry, upgrade and uninstall against fake harness binaries
(prior art: `harness_fixture/matrix.rs`), run on cmux-ci.
