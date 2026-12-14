# macOS VM matrix: a pool of VM hosts, one leg per major, failover on a host problem (2026-12-04)

Where: nightly.yml jobs `macos-matrix-vm`, `macos-matrix-retry-route`, `macos-matrix-vm-fallback` and
`macos-matrix-nightly` (now the aggregator); runner-preflight's `vm_route` output; `.github/macos-vm-pool.json`;
`scripts/ci/nightly-steps/macos-matrix-gate.sh`; `scripts/ci/macos_matrix_gate.py retry-route` and `aggregate`.

Leo, on the gate failing on cmux-lawrence-2: "A host problem why dont we move them to more macs too?" and "surely you
can think of more sophisticated solutiosn". The gate stays, and stays blocking: publication still waits for
`macos-matrix-nightly`'s pass (nightly-next-one's await-job, publish-nightly's `verdict` and `checked`), unchanged.

How it runs:

- The pool (`.github/macos-vm-pool.json`) names runner labels only: a ring (cmux-macos-vm-1 to -5, then
  cmux-lawrence-2) and an affinity label per major, so each host caches one or two images. Which Mac carries a label,
  and how many VM runners it has (packed by cores and RAM: no CI job holds a whole Mac), is the fleet's, in its own
  notes. Any other cmux-macos-vm-N label the census shows joins the ring in number order, so a new host is a runner
  registration, not a change here. Signing hosts carry no such label: the gate refuses a signing keychain.
- runner-preflight (`NIGHTLY_VM_POOL`) routes each images.json major: its affinity label when the census shows an
  online runner carrying it, else the next online label in the ring; its fallback is the next online label after
  that (never the same; empty when there is none). A label's VM slots are its online runners (at most 2, the two
  macOS guests a Mac may run). No pool label online: `vm_host=offline`, the legs are skipped and nothing is
  published, as before. An unreadable census routes by affinity with the ring fallback and one slot.
- A leg's `runs-on` reads its label as a placement job's output by the leg's index (`vm_host_<i>` of
  runner-preflight, `host_<i>` of the retry route; at most 6 legs, `VM_LEGS_MAX`), never `matrix.host`, so the
  single-host-fallbacks check settles it and no public file names a host.
- `macos-matrix-vm`: one leg per major on its routed label (`--majors`), no shared concurrency group. The gate takes
  one of the host's VM slots (`NIGHTLY_MATRIX_VM_SLOTS`, from the route) around vm.sh, one pull at a time per host, and marks the majors it uses, so two legs on
  one host never evict or sweep each other's image. It writes leg.json {major, host, leg, verdict, reason, seconds,
  checked}, uploaded as `macos-matrix-leg-<attempt>-<major>-<leg>` beside the evidence.
- `noroom`: an image that would take the host under its 100 GB floor even after the LRU eviction of other cached
  majors and the host's reclaimer, or no VM slot within the bound. A primary leg exits 0 on noroom or cannot-run.
- `macos-matrix-retry-route` (a light runner) lists each major whose primary leg said noroom or cannot-run, or said
  nothing (its runner died), and that has a fallback; `macos-matrix-vm-fallback` runs the same steps (one YAML
  anchor) for those on their fallback label.
  A `fail` is the build's and never runs elsewhere.
- `macos-matrix-nightly` (a light runner) aggregates: a fallback leg's verdict replaces its primary's noroom or
  cannot-run; `pass` only when every images.json major passed and all legs checked the same build; it keeps the
  `verdict` and `checked` outputs and the "macOS matrix passed" marker step, and writes a major/host/verdict/seconds
  table to the summary.
- await-job: the aggregator is listed only once its legs end, so a missing job is waited for while a job named
  "macos-matrix-nightly ..." (a leg, the retry route) runs, and for the grace after.
- The images stay cached per host (`NIGHTLY_MATRIX_ROOT/cache/<major>`), refetched only when the pin changes; free
  space counts what macOS gives back for an important write (purgeable space).

Limits: a leg queued on a host whose runner died after the preflight still waits for GitHub's queue bound; the
signing job's 180-minute hold then fails closed. The pool's runner labels are registered by the fleet.

nightly.yml size: the pool's jobs share one step list, and long `runs-on`/`if` values repeated across jobs are now
YAML anchors (`shared-*`), which keeps the file under 480,000 bytes with the same jobs as parsed YAML.

Tests: tests/test_ci_macos_matrix_gate.py (legs, noroom, slots, in-use markers, retry route, aggregator, wiring),
tests/test_nightly_runner_preflight.py (the router).
