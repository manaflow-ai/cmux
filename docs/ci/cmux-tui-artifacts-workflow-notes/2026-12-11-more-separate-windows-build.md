This lane publishes the raw cmux-tui, cmux-relay, and chatmux-relay
binaries. The Cloudflare Worker is a separate deployment artifact and
its npm audit must not block these commit-addressed files.
Windows builds in build-windows, its own call: the Windows leg took
24 min (p90 32) against 14 for the macOS legs, and while it was in
this call every tree, and so every nightly-next promotion, waited
for it (2026-10-21: it ended last in 217 of 219 published trees).
