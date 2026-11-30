# 2026-11-29-fast-tier-fleet-mac-linux

Above `fast-tier-fleet-mac:`'s `runs-on:` in `.github/workflows/cmux-next.yml`.

Leo, 2026-11-29 (paraphrased): single-label runners must stop taking over entire Macs; follow CI v2 / RFD 0030.

`fast-tier-fleet-mac` only submits two `cmux-ci run --class light` steps and waits on them; the suites build and run
on a fleet Mac the controller's capacity ledger admits. It ran on the gateway Mac because the client was installed
there. It now runs on the Linux gateway runner (`vars.CI_EVAL_STEP_GATEWAY || 'cmux-linux'`) with the fleet-client
action's `CMUX_CI_CLIENT`, as `release-compile-fleet` and the other gateway jobs do.

A Linux waiter holds no Mac, so its queue wait is 2400 s, not 1200 s: on 2026-11-28 (run 46176332738) the gateway
Mac waited 1200 s on a queued step, gave up, and `cmux-next fast tier` then took a second Mac for the same suites.
Waiting longer on Linux keeps the step's place in the ledger's queue and costs no Mac.

Sample, 2026-11-28 13:12Z to 19:42Z (ci-per-pr-feed, feat-cmux-next pushes): `fast tier (build fleet, mac
fallback)` held 104 Mac-min over 5 jobs, and `cmux-next fast tier` 318 over 12, most of it after a queued hand-back.

`vars.CI_FAST_TIER_FLEET_MAC_ON_LINUX = '0'` put the job back on the gateway Mac with its 1200 s queue wait.

2026-11-29, goal linux-pickers-gone (no Linux `runs-on` reads a repository variable): #68654 made an unset switch
read `'0'`, so the job resolved to the gateway Mac reading, and `runs-on` is now exactly that reading. The waiter
steps key on `runner.os == 'Linux'`, so a Linux label added to `runs-on` as a literal brings them back with their
2400 s wait; no variable moves the job.
