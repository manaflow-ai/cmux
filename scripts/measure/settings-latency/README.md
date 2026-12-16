# settings-latency

Times every Settings control in a running, isolated, tagged cmux build: the gesture a person makes
(click a switch, pick a menu item, drag a slider, pick a radio) to the DOM showing the new value and
to the next frame, and counts the times a control showed its old value again afterwards (a flicker
or a rollback). It also clicks four Text size steps 40 ms apart and checks that the last one stays.

```sh
cmux --app-socket "$SOCKET" ui goto settings/general
cmux --app-socket "$SOCKET" browser page eval "$(cat scripts/measure/settings-latency/probe.js)" > general.json
```

It writes real settings (and puts each back): never run it against the person's own cmux.

The CI check for the same thing, with the host holding every write, is
`webviews/src/pages/settings/optimisticWrites.test.tsx`: a control that does not show its value
before the host answers, or that takes longer than its budget, fails it.
