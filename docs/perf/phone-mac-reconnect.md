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

Pending: the n=16 fleet run on this PR's head (cmux#70069) fills this in.

Earlier p50s from the first part 1 lane (LTE profile, n=16, 0/16 failures), in ms direct/relay: handoff idle 46/79,
handoff duress 678/336, sleep idle 76/151, sleep duress 1335/1254; first content ~384-450.
