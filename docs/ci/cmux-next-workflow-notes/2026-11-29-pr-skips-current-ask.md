# 2026-11-29-pr-skips-current-ask

Above `if: ${{ !cancelled() && (inputs.same_tree_sha == '') && github.event_name != 'pull_request' }}` in job `push-head-preflight` in `.github/workflows/cmux-next.yml`.

note-87. A pull request skips it (its step only asks on a feat-cmux-next push; dependents take a pull request as current): about 7,000 PR runs a day held a runner to print current=true.
