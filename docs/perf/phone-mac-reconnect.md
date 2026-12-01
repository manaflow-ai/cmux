# Phone to Mac reconnect time

Leo-ask: ask-65a499bd46. Leo, 2026-11-30 ~05:50Z: "no, but this is specifically phoen to mac and back. it doesnt
reconnect fast enough, it doesnt stay healthy fast enough, it doesnt recover well enough, ..."

Part 1 measures time-to-usable after each event, with p50 and p95 at n>=16 per cell.

| target | bound |
|---|---|
| app back from the background, to cached content | < 1 s |
| app back from the background, to live | < 2 s |
| a path change (Wi-Fi to cellular and back, 5G/LTE handoff) | no visible drop (p95 < 1 s, 0 failures) |

## How to rerun

Link layer (the real Rust phone client and Mac host behind cmux-fault's shapers; Linux or macOS, no simulator):

```
scripts/measure/phone-mac-reconnect.sh                       # default cells, n=16, direct+relay, idle+duress
cmux-ci test --timeout 7200 -- bash scripts/measure/phone-mac-reconnect.sh jobs=8 n=16   # on the fleet
```

The build needs more than a lane session's 5 GB memory cap (rustc on cmux-mobile-link is OOM-killed even at -j1), so
run it on the fleet from a lane. The long background cells are split by seed, one fleet job each:

```
for s in 0 4 8 12; do cmux-ci test --timeout 18000 -- bash scripts/measure/phone-mac-reconnect.sh \
  cells=bg-600 n=4 seed=$s paths=direct loads=idle; done
```

Simulator (the app's foreground to the first terminal frame and the first input, ResumeFromSwitchUITests):

```
cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA --arg test \
  --arg ui=ResumeFromSwitchUITests --artifact artifacts/ios-sim/evidence.zip
```

Then merge any number of logs into one table and one JSON reading:

```
scripts/measure/phone-mac-reconnect-report.py LOGS... --markdown OUT.md --json OUT.json
```

The JSON (`phone-mac-reconnect/v1`) is what the NOW metric reads.

## Cells

| cell | what it does |
|---|---|
| `bg-SECONDS` | iOS suspends the app: the link is parked, the network is dark for SECONDS, then the app returns |
| `wifi-cell`, `cell-wifi` | the old path's sessions go dark and the phone roams to the new path at once, with no stall |
| `handoff` | a 5G/LTE handoff with a 1-3 s stall |
| `airplane` | a 30 s outage both ways, with the link not parked (iOS does not tell the app) |
| `sleep` | the Mac sleeps 60 s, then wakes |
| `failover` | the relay (or the direct path) is killed mid-session |

`resume_ms` runs from the event's end to the first fresh record on the phone (live). `ttfc_ms` is first content.

## Results

Link leg, n=16 per cell, 0/16 failures in every cell, fleet run
[46490787243](https://github.com/manaflow-ai/cmux/actions/runs/46490787243) on e18e4d534aaa (8-core runner).
Time to live (first fresh record after the condition ends), p50/p95 in ms. Bold misses the target.
30 of 32 cells meet it. First content p50 is ~345-418 ms for background/outage cells and 66-274 ms for path cells.

| cell | target | direct idle | direct duress | relay idle | relay duress |
|---|---|---|---|---|---|
| bg-5 | 2,000 | 85/86 | 265/403 | 158/160 | 251/326 |
| bg-60 | 2,000 | 73/74 | 1,354/1,878 | 147/149 | 1,223/1,292 |
| wifi-cell | 1,000 | 23/23 | 45/46 | 45/46 | 45/46 |
| cell-wifi | 1,000 | 3/3 | 3/3 | 5/5 | 5/6 |
| handoff | 1,000 | 37/37 | 391/965 | 74/75 | 329/482 |
| airplane | 2,000 | 109/111 | 966/1,236 | 110/112 | 957/1,218 |
| sleep | 2,000 | 72/74 | 1,360/1,956 | 147/149 | 1,220/1,310 |
| failover | 2,000 | 36/38 | 37/38 | **9,788/9,792** | **2,624/9,603** |

Findings:

- Relay failover misses: ~9.8 s matches the 10 s keepalive `BEAT`
  (`cmux-next-ios/rust/crates/cmux-mobile-link/src/keepalive.rs`). A dead relay seems to be noticed only when a beat
  goes unanswered, not when the socket closes. This is the fix candidate for part 3 ("recovers").
- Under duress, bg-60, sleep and the handoff p95 are close to their bounds (1.9 s of 2 s; 965 ms of 1 s).
- Path changes (wifi-cell, cell-wifi) stay under 50 ms to live, so they cause no visible drop at the link layer.
- bg-600 (10 min away, direct, idle), n=16 as 4 fleet jobs of n=4 on 8e31e5666c99, 0/16 failures, meets:
  p95 876 ms (nearest rank 16 of 16 = the max over jobs), p50 378-467 ms (job medians 378, 384, 403, 467),
  first content p50 414-559 ms. Runs [46524486955](https://github.com/manaflow-ai/cmux/actions/runs/46524486955),
  [46524490725](https://github.com/manaflow-ai/cmux/actions/runs/46524490725),
  [46524510323](https://github.com/manaflow-ai/cmux/actions/runs/46524510323),
  [46524532426](https://github.com/manaflow-ai/cmux/actions/runs/46524532426).
- Pending: bg-3600 (split by seed across fleet jobs) and the simulator foreground leg
  (`ResumeFromSwitchUITests`); this section gets them when they land.

Earlier p50s from the first part 1 lane (LTE profile, n=16, 0/16 failures), in ms direct/relay: handoff idle 46/79,
handoff duress 678/336, sleep idle 76/151, sleep duress 1335/1254; first content ~384-450.
