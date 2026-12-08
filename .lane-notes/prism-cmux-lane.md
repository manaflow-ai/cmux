# Prism cmux product-lane audit

Status: blocked on owning repository. No cmux product fix or PR is warranted.

## Scope

- Repository: `manaflow-ai/cmux`
- Worktree: `/Users/cmux/.wt/checkouts/cmux/lane--prism-cmux-lane`
- Branch and head: `lane/prism-cmux-lane` at `29003fe5bfeecfdf1abcd8cba03bc1f2d46e451e`
- Prism input path: `webviews/src`

## Harness

Command used for the baseline and warm repeat:

```sh
/usr/bin/time -p wt new manaflow-ai/cmux lane/prism-cmux-probe \
  --topic "Prism dogfood product path" --files webviews/src --prism-view --json
```

First run at commit `0ba369c45964feedc4fc3045dbaa6e95077044a0` returned exit 0 and JSON
`prism.view=false`, `reason=materialized`. Prism view creation took `1.04 s`, then Darwin's
real-checkout requirement materialized an ordinary worktree in `21.555 s`. The command reported
`real 23.05`, `user 4.03`, `sys 19.44`. The fallback record in
`~/.cache/wt/prism-fallback.jsonl` is `reason=materialize`, `error="wt new requires a real checkout"`,
`written=0`, `removed=0`.

The warm repeat on the same tree returned exit 0 and JSON `prism.view=false`, `reason=git-checkout`,
`detail="using the local Prism store for checkout seeding"`, with `real 33.41`, `user 3.75`,
`sys 16.47`. The host warned that free disk was 18 GiB and ran its pressure pass. Both paths
produced readable worktrees at the requested cmux commit.

## Finding and blocker

The cmux tree contains no Prism checkout implementation or product call site. Product searches
find only public Prism look fixtures, gallery fixtures, and generic fallback tests. The observed
fallback is emitted by `leo-workspace/tools/wt`, which owns Prism view materialization and the
Darwin real-checkout policy. There is no cmux crash, strict regression, or causal product code
change to put in a cmux PR. The infra/workspace owner should fix or accept the fallback behavior
and rerun this harness if a strict product requirement changes.
