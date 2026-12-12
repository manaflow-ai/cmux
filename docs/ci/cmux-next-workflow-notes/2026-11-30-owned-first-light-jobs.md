# Owned-first light jobs

Above the `runs-on` of `ci-guards.yml`'s `workflow-guard-submodule-forward-only`, `workflow-guard-history`,
`workflow-guard-source-lints`, `guard-status` and `ci-web.yml`'s `web-subarea-scope`, `react-apps-check`,
`webviews-test-durations`, `web-status`.

`cmux-lane-host-linux` is the label of the team's warm agent-host runners: these jobs start there with no VM boot, and a
pool runner takes the label when a job has queued a while, so a busy agent-host fleet never strands one. These jobs run
python and git only: no docker (agent-host runners are containers without a socket), no secrets, no cargo build. Heavy
or docker jobs stay on `cmux-linux` / `cmux-has-netem` (2026-11-29-lane-host-heavy.md).
