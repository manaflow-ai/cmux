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
| 5 | Token expiry | An expired or revoked credential shows "sign in again" with one action; no spare keeps failing | `hub/session_auth.rs`, `hub/pool/auth.rs` |
| 6 | Upgrade | A newer release is detected and offered; new sessions use the new binary; running turns are not cut | `harness_health/{latest,update_plan,update_prepare}.rs` |
| 7 | Uninstall | A CLI removed while the app runs goes back to Install; no spawn loop and no stale entry | `harness_health/inventory*.rs`, `config/discover.rs`, `hub/rediscover.rs` |
| 8 | Sign out | Every credential the harness reads is removed, with a readback that says so | `agent_login/machine_sign_out.rs` |

## Matrix

Status per harness and step, from a code audit (2026-12-01). `ok` = fine in code, `bug` = PR linked, `gap` = no path
exists yet. The fleet walk below checks these on a real Mac.

| Step | Claude | Codex | OpenCode | Gemini CLI | Antigravity | pi |
|------|--------|-------|----------|------------|-------------|----|
| Install | ok | ok; GUI uses a second npm path | bug: no installer, #70628 | bug: no installer, #70628 | ok in Rust; GUI line cut at 1024 bytes, #70508 | bug: no Install anywhere, #70628 (Rust side) |
| Detect | ok | ok | bug: misses `~/.opencode/bin` and npm/bun/pnpm dirs, #69772 | bug: same, #69772 | ok | gap: only `pi-acp` checked, not `pi` |
| Sign in | ok | ok (device code, key) | ok, key only | ok, key on the card; Google sign-in in Settings | ok | gap: no sign-in (pi-auth PR) |
| Switch account | ok | ok | gap: sign out, then in | gap: same | bug: signed-out spare reused, #70596; pool ignores `GEMINI_HOME`, #70800 | bug: #70596; pool ignores `PI_CODING_AGENT_DIR`, #70800 |
| Token expiry | ok | ok | bug: terminal login not seen, #70574 | bug: same, #70574 | bug: #70574, #70596 | gap: re-login not seen (pi-auth PR) |
| Upgrade | ok; manual Update left chats on the old binary, #70813 | bug: old managed pin, #70580; #70813 | ok; #70813 | ok (brew shown, not run); #70813 | no offer; agy updates itself | ok; #70813 |
| Uninstall | bug: removed CLI path kept, #70600 | bug: #70600 | bug: #70600 | bug: #70600 | bug: #70600 | bug: #70600 |
| Sign out | ok | ok | bug: no sign-out, #70583 | ok (shares its key with Antigravity) | bug: key left, #70583 | gap (pi-auth PR) |

Known by design: a turn that failed on expiry is not resent after sign-in (a resend is a paid request; the person
sends again). Brew installs are shown as outdated but never updated automatically.

## Walk on both profiles

- Fresh profile: `cmux app try` on a fleet Mac with an empty profile, then every step above for each harness.
- Existing profile: the same, starting from a profile with every harness installed and signed in.

| Step | Harness | Fresh | Existing | Finding | Screenshot | PR |
|------|---------|-------|----------|---------|------------|----|
| (walk pending) | | | | | | |

## Journey test

cmux#70576: `every_agent_walks_the_whole_lifecycle` drives install, detect, sign in, expiry, upgrade and uninstall
against fake harness binaries (prior art: `harness_fixture/matrix.rs`). It passes locally; the cmux-ci fleet run is
pending.
