<!-- Before drafting or revising this description, read ../STYLE.md. Lead with the problem and the resulting behavior, keep it proportional, and delete any section or checklist line that does not apply. -->
<!-- Performance change (a bench, p50/p95/p99, frame, CPU, memory or latency claim)? Title it `perf(scope): what changed, <metric> <before> → <after>`, and make the first lines `**Measured:** <before> → <after>` and `**Bench:** <the command>`, so each win is attributed to the PR that made it. gh-merge-green warns when either is missing. -->
<!-- First pull request here? docs/start-here.md covers what reviewers look for and what CI runs for you: https://github.com/manaflow-ai/cmux/blob/main/docs/start-here.md -->
<!-- Internal notes, measurements and ops tooling go to the maintainers' private repo, not here. -->

## Summary

<!-- The concrete problem, and what a user or API caller can do after this change. Explain as much of the mechanism as a reviewer needs to assess it; link deeper design or implementation detail. If this closes an issue, say `Fixes #1234` here. -->

## Benefits / Drawbacks / Side effects / Past data

<!-- Required when this changes product behaviour or data a person already has (chat history, the chat store, settings, journals); delete it otherwise. Never a gate: Leo's approval card shows these four lines, and shows the section as missing when it is. One line each:
- Benefits: what gets better, with a before/after number where there is one
- Drawbacks: what gets worse or harder, or "none found" with what you checked
- Side effects: what else behaves differently (other readers, other surfaces, timing, disk, CPU)
- Past data: what happens to what is already on disk or in settings: read as before, rewritten (losslessly?), migrated, or lost; and whether an older build can still read it
-->

## Leaned on

<!-- Optional. Delete this section when nothing applies; it is never a gate. When a sourced perspective decided a choice in this change (a design lens, a doc, a talk, a post), write one line per choice: the lens or source, its URL, and the decision it shaped.
Example: - Kenton Varda: https://blog.cloudflare.com/introducing-workers-durable-objects/ — one Durable Object per machine, not per team -->

## Testing

<!--
Say what ran, what passed, and what that establishes. Keep these apart:
- Tests added vs. tests executed. Name the command or CI lane that ran them; a green job whose tests were skipped is not coverage.
- Compiled vs. ran vs. checked live in a tagged build.
- Anything still unverified, stated once, next to the claim it limits.
Bug fix? Name the focused command that fails on the base and passes on the head, then add
`### Observed / Not run`: what you ran and saw, then what you only read or didn't run.
gh-merge-green warns when a fix PR has no Observed section.
The contributor verification ladder suggests the first useful check for each kind of change:
https://github.com/manaflow-ai/cmux/blob/main/docs/contributor-verification.md
-->

## Changelog

<!--
Keep this section. Write one line for the release notes, or `none` for internal-only changes (CI, tests, docs, refactors, build scripts).
Start with Added:, Changed:, Fixed:, or Removed:, then say in present tense what a user sees rather than how it was built. Leave out the PR link and credit; /release adds both.
Example: Fixed: Closing the last workspace no longer unfolds a collapsed sidebar group above it
Left empty or deleted, /release falls back to the PR title and flags the PR for a human to check. Don't edit CHANGELOG.md in this PR.
-->

## Proof

<!-- Before/after screenshots or a short clip for anything user-visible; otherwise one line on why not (e.g. CI only).
Native app UI: paste what `cmux-ci capture <head sha> --state <scene:NAME|tour:NAME> --pr <N>` prints (real light and dark stills of a fleet build), add the media-tour label, or write `No capture: <why>`. When a capture or media-tour label is used, add these two body lines after viewing the after image:

Viewed after image: yes
Visual verdict: <one sentence: would Leo accept this next to ChatGPT/Claude?>

The pr-capture-check job warns on a native UI change without the required evidence or review proof. -->

<!-- iOS change (anything select_flows.py picks: cmux-next-ios/**, Packages/iOS/**, the shared crates it lists)? Build and look at it on an always-on pair first: `scripts/ios-live/ios-live pair` leases a booted iPhone simulator already paired with a cmux NEXT Mac and prints both screenshots in seconds; `pair swap` puts your change on the phone, `pair up` on both apps, `pair video`, `pair tap` and `pair grid` (the phone terminal against the Mac's). Then run `cmux ios verify` on the pushed head. It merges a moved base first, runs the affected flows on the fleet's warm simulators (pair-e2e when a pairing flow is touched), diffs the screens against the last green build, and posts the proof record the `cmux/ios-fast` gate needs at the current head. A visual change also needs that screen or video diff before it lands. Format: ci/proof-record/README.md. -->

<!-- Performance change (the perf label, or a perf word in the title or description)? Record the deltas so we can look back on them: add a section like the one below, with before and after from the same harness (or, under that heading, `No perf numbers: <why>`). The pr-perf-section-check job warns on a perf PR without one; docs-only PRs are exempt.

## Performance

| metric | before | after | delta | harness or run link |
| --- | --- | --- | --- | --- |
| sidebar open p50 | 182 ms | 113 ms | -38% | https://github.com/manaflow-ai/cmux/actions/runs/... |
-->

## UI review

<!-- Required for changes under webviews/ or CmuxNext UI paths. The advisory check only warns when this section or its verdict is missing; it never blocks a PR. Run the ui-review skill and paste its verdict and ranked findings here. Remove this section when the PR does not change UI. -->

Verdict: blocked | approve with changes | ship it
Try: `scripts/cmux-next/try-pr.sh N` <!-- this PR's number: a reviewer opens it in a copy of cmux NEXT before reading the diff; or `Try: none, <why>` -->

### Findings

<!-- Use file:line and Before | After | Why. Rank blockers, should-fix items and nits. Write `None` when a category is clean. -->

Blockers
- None

Should fix
- None

Nits
- None

### Needs a human / needs a device

- None

## Checklist

- [ ] Behavior changes have added or updated tests, or Testing says why not
- [ ] UI, settings, menu, schema, help-text or user-facing docs change: [localization audited](https://github.com/manaflow-ai/cmux/blob/main/skills/cmux-localization/SKILL.md), and the result is stated above
- [ ] New or changed v2 socket method allowlisted for `cmux ssh`: the [relay authorization questions](https://github.com/manaflow-ai/cmux/blob/main/skills/cmux-socket-policy/references/remote-relay-authorization.md) are answered above
- [ ] iOS connectivity, auth, lifecycle, workspace action, terminal I/O or mobile RPC contract change: [deterministic soak coverage](https://github.com/manaflow-ai/cmux/blob/main/docs/ios-connectivity-soak.md) updated, or explained why existing coverage still applies, with the affected workload result recorded
- [ ] User-facing docs updated if needed
- [ ] Reviewed with a subagent before merge ([cmux-review](https://github.com/manaflow-ai/cmux/blob/main/skills/cmux-review/SKILL.md)), and all bot and human review comments resolved
