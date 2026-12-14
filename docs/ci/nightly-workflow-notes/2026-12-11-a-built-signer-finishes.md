# nightly.yml: a signer with a built app finishes

Above `- name: Leave the push slot to a newer nightly-next push` (job `nightly-next-one`).

Newest-wins is for work that has not started. With the signer split, nightly-next-one starts only after
nightly-next-build has compiled the app and handed its digest over (`needs.nightly-next-build.outputs.app_sha256`).
Leaving the slot then threw that build away: the newer push's run compiled again, and under a steady flow of
pushes every signer left and none published (2026-12-11 07:35Z-10:36Z: twelve nightly-next runs, one publish).

Now the signer leaves only when no built app is waiting (the compile-on-signer path, where it has not started).
With a digest it signs and publishes; the newer push's run waits its turn in the signer queue and publishes after.
The build-slot leave in resolve-nightly-cmux-tui-client is unchanged: a newer push still wins before any compile.
Test: tests/test_nightly_built_signer_finishes.py.
