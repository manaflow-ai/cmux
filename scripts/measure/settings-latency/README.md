# settings-latency

Times Settings controls in a running, isolated, tagged cmux DEV build over its debug socket
(`debug.page`): for every switch on each pane, and for each Text size and Density choice, it
starts a page-side wait for the new state, clicks the control as a person does, and records the
time to the state showing. It then watches for the old state coming back (a flicker or a
rollback), and clicks four Text size steps back to back to check that the last one stays.

```sh
python3 scripts/measure/settings-latency/drive.py "$TAG_CLI" "$SOCKET" out.json [PANE ...]
```

`$TAG_CLI` is the tagged app's own `cmux` (it opens each pane with `ui goto settings/PANE`).
`floor_ms` in the output is the socket's own cost; subtract it to compare two builds.
It writes real settings (and puts each back): never run it against the person's own cmux.

The CI check for the same thing, with the host holding every write, is
`webviews/src/pages/settings/optimisticWrites.test.tsx`: a control that does not show its value
before the host answers, or that takes longer than its budget, fails it.
