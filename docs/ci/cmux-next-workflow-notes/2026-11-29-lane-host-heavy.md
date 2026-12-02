# Lane-host heavy jobs

Above the `runs-on` of `cloud-journey-pr.yml`'s `journey` and `seed`, `cloudflare-relay.yml`'s relay job and
`migrate-journey-pr.yml`'s `migrate`.

Jobs queued on bare `cmux-fleet-linux-x64` may start on lane-host runners: containers on spare capacity at low CPU
weight, with no docker. A long cargo build there can starve until its timeout. These jobs build the cmux-tui workspace,
so they ask for `cmux-has-netem` beside the label, as note-206: every pool VM registers it and lane-host runners do not,
so they never start these. Light jobs on the bare label (the janitors, canaries) still use the spare capacity.

backend.yml's docker jobs (`preview`, `deploy-staging`, `deploy-development`, `promote-production`,
`chief-off-production`, `deploy-production`: buildx for wrangler's container builds) and `journey-staging` (the Linux
cmux-tui build) ask for the same pair, since a lane-host runner has no docker.
`tests/test_ci_lane_host_heavy_jobs.py` fails any workflow job with a docker step on the bare label.
