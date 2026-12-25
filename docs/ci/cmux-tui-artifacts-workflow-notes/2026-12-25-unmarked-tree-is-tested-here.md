cmux-tui-artifacts.yml, tree-preflight, `daemon_tested`:

A published tree whose source.json says daemonTests "separate" is
promotable only with tree/<key>/daemon-tests.json. Its owner run
may never write it (a branch run whose publish-tree failed or whose
daemon tests stay queued: tree c77d397b3a9f, 2026-10-14, blocked
every feat-cmux-next promotion with that key), and a lane-branch
push publishes without them (daemon-policy). Any testing run
(daemon_tests true, not main) then runs them and writes the marker.
It defers only to an active feat-cmux-next push that published the
tree (source.json "run", cx-y0nf2): that run tests it and requests
the promotion itself, and a second test job here would queue on
the promote runner. Any other active publisher may never test it
(a lane-branch push) or never requests promotion (a pull request
or dispatch run), so it is tested here. The election above is
skipped for a published tree, so this is one run lookup, only for
an unmarked one. A lookup that fails, or names this run, tests.
