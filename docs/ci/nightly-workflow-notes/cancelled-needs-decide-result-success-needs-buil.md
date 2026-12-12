# nightly.yml: if: "!cancelled() && needs.decide.result == 'success' && (needs.build-nightly-app.result == 'success

A timed-out pick-nightly-build-runner must not skip this job (see build-nightly-app's `if`).
