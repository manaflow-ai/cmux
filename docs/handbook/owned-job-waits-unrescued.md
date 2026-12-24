# Owned job waits need a rescue route

A person sees a same-tree pull-request dispatch stay queued on the owned side lane even though placement selected a Blacksmith macOS pool. A bot rerun can repeat the wait because the job's runner expression only recognizes the original `pull_request` event.

The root cause is an event guard that treats `workflow_dispatch` as unrelated to its pull request. Same-tree dispatches carry the pull-request origin in their inputs, and the placement job already records the selected Blacksmith pool and runner. When the runner expression ignores those outputs, a held owned job has no rescue route.

Every held owned job needs a rescue route. For a same-tree pull-request dispatch, attempt one may use the Blacksmith label selected by placement. Later bot reruns may use that placement's rescue label. Other dispatches, including daily, tip, base, and push-origin runs, keep their existing side-lane route.

A heavy job also needs to say how big it is. The base tier's daemon tests named only the shared label, so they were placed as a small job: some were refused for memory after half an hour, others compiled so slowly that the time limit ended them before a test ran. Attempt one of a base tier run now asks for a machine by size (`cmux-size-<N>c`, `cmux-mem-<N>g`). A rerun falls back to the shared label.

## Detector

`tests/test_ci_owned_job_wait_rescue.py` evaluates the affected `cmux-next.yml` routes for a same-tree pull-request dispatch and verifies that the placement's Blacksmith label is used while unrelated dispatches remain on the side lane. It also checks that the base tier's first attempt names at least the cores and memory the daemon tests use, and that every other run keeps the shared label.
