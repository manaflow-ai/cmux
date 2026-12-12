# Onboarding and provider account matrix (Leo ask ask-5b99fd3030)

**Evidence date:** 2026-12-11  
**Scope:** cmux NEXT first run, account setup, model picker, Cloud/integrations, and the
provider/harness names Leo called out.

The earlier research entry (#4710) records that all 216 end-to-end persona cells were
unknown; fakes and public guides do not prove provider login, entitlement, billing,
native terminal output, or Cloud provisioning. This matrix carries that warning forward
and ties each requested clause to the landed surface or the next falsifiable check.

| # | Clause | Landed evidence | Remaining check |
|---|---|---|---|
| 1 | Login | #77481 (merged 2026-12-09, '7b9c451c710c') fixes Claude detection and adds browser ChatGPT sign-in; #79447 (merged 2026-12-10, '24a2aff5b243') gives every major provider one account stack and browser/device flows. | Fresh profile: cancel, retry, and complete each sign-in; assert no orphan account/home. |
| 2 | No account | #78786 and #79388 (both merged 2026-12-10) polish the immersive first-run sequence and post-onboarding setup. | Clean profile with no provider: first prompt must show a clear install/sign-in action and never look ready. |
| 3 | Premium | #80307 (merged 2026-12-11, 'c9a354f40765') renders plan names, 5-hour/weekly usage and reset times in Settings > Models and the picker. | Verify paid Claude/Codex/Antigravity rows preserve plan and usage after relaunch. |
| 4 | Non-premium | #77275 (merged 2026-12-08, '8be2270c5be0') makes Particle-1 free for signed-in people without a plan and labels Non-ZDR. | Verify a signed-in no-plan person can send the first prompt and sees the data-retention explanation. |
| 5 | Integrations | #76885 (merged 2026-12-08, '75c2e17c3dd1') unifies Cloud GitHub auth across Settings, Add Project and the repository picker; #77032 (merged 2026-12-08, 'f38e6d56fe95') routes Cloud/billing hand-offs through onboarding. | Exercise GitHub App, local GitHub login and Skip from a clean profile, then return to the same onboarding step. |
| 6 | Claude | #77481 and #79447 cover detection, browser sign-in, account stacks and cancellation cleanup. | Real Claude account on a clean profile: sign in, sign out, re-add, and switch from the picker. |
| 7 | Codex | #79447 covers browser default, device-code fallback and account labels; #80307 covers usage/reset display. | Exercise ChatGPT Plus/team and device-code-disabled org paths; assert the selected account is unchanged on model-only picks. |
| 8 | OpenCode | acpmux's provider catalog and account/model picker include OpenCode; #79898 (merged 2026-12-11, '52fd9787361f') makes Chief's harness menu list the same catalog as the picker. | Install/configure OpenCode on a clean profile and verify setup, first reply, sign-out and reconnect. |
| 9 | DeepSeek | acpmux names DeepSeek and documents the DeepSeek Harness/OpenCode route (cmux-tui/crates/acpmux-tui/src/agent_names.rs, cmux-tui/crates/acpmux/README.md). | Run a real DeepSeek key/subscription path; verify its account row, model selection and failure copy. |
| 10 | Gwen 2.8 Flash (literal ask) | No Gwen identifier exists in the current catalog (repo grep at feat-cmux-next, 2026-12-11); the provider catalog is extensible and currently has Gemini/Qwen entries. | Resolve the intended provider/model name, then add a catalog fixture and run the same setup/sign-in/readiness checks. |
| 11 | Next | All evidence above targets feat-cmux-next; #77011 (merged 2026-12-08, '488ed3af8cd5') gives onboarding one hand-off route for System Settings, permissions and harness sign-in. | Read back the merged head in the next NIGHTLY with the clean-profile matrix; no PR-only result counts as done. |

## Value, teaching and polish acceptance

Every row passes only when the first screen names the next action, explains why a
provider is unavailable, and preserves the person's place after a browser, terminal,
System Settings or billing hand-off. The picker and Settings must show the same account,
plan and readiness state; a retry must be visible after a failed or cancelled flow.
The clean-profile run is the detector: one provider ready, one cancelled and all absent
must produce three distinct, actionable states without a false “ready” prompt.

## Receipts

- Merged PRs: #76885 ('75c2e17c3dd10de1b6227d665e973449d27e2978'), #77011
  ('488ed3af8cd5d135149a3e8122c62c8f20ac9298'), #77032
  ('f38e6d56fe9593fe276a184405a1e1880e7d4753'), #77275
  ('8be2270c5be0262e97d795aa1892176834e839d6'), #77481
  ('7b9c451c710c4d925b11b4a6ffd5f4dcd26139c3'), #78786
  ('81aee00bdec09f6e62fc3665561354aa15576cf2'), #79388
  ('e117f274ff4db346a8308c05e05be5014113b9a5'), #79447
  ('24a2aff5b243c782ce5983077d931d831fbd1a4a'), #79898
  ('52fd9787361f44bbb0f89c5632bf47533650d2a1'), #80307
  ('c9a354f4076595c6b7efae9342e9921f9bd1d292').
- Research: hq #4710 and docs/findings/2026-11-20-onboarding-auth-readiness.md.
- Detector: clean-profile three-state readiness check above; the earlier cloud matrix
  explicitly records that no automatic gate existed.
