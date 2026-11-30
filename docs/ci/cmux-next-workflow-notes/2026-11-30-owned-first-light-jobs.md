# Owned-first light jobs

Above the `runs-on` of `ci-guards.yml`'s `workflow-guard-submodule-forward-only`, `workflow-guard-history`,
`workflow-guard-source-lints`, `guard-status` and `ci-web.yml`'s `web-subarea-scope`, `react-apps-check`,
`webviews-test-durations`, `web-status`.

Leo, 2026-11-29 13:30Z: "you guys should prob be moving more ci stuff over to a couple of the ovh servers, scale 6 or
whatver. and finding a use for scale 4. some of the cherry ones could probably take a few too. they also have tons of
ram. and scw-1 has tons of ram."

`cmux-lane-host-linux` is the label leo-workspace `tools/lane_host_runners.py` registers (lw#16028). Since lw#16127
each owned box (hetzner-robot, ovh, cherry, scaleway) keeps `owned_warm_runners` (2) idle runners on it, so these jobs
start on an owned box with no VM boot. cmuxterm-hq `runner_pool.py` (hq#42136) starts a GCP JIT runner for the label
only after a job has queued 120 s, so a busy owned fleet never strands one. These jobs run python and git only: no
docker (lane-host runners are containers without a socket), no secrets, no cargo build. Heavy or docker jobs stay on
`cmux-linux` / `cmux-has-netem` (2026-11-29-lane-host-heavy.md).
