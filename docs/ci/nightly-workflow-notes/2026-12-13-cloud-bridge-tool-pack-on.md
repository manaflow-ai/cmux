# nightly.yml, job `build-sign-notarize-nightly`: the Cloud v2 bridge ships as a tool pack by default

cmux#77822 (merged 2026-12-12) made `bin/cmux-cloud-v2-bridge` (89.1 MB, almost all Bun's runtime) a tool pack that
downloads on first Cloud use, but the split ran only with the repository variable CMUX_NEXT_TOOL_PACKS=1, which is unset.
So NIGHTLY 4905109563301 still shipped the bridge in the app (869.8 MB installed).

The split now runs unless CMUX_NEXT_TOOL_PACKS=0. It splits only the bridge (CMUX_NEXT_TOOL_PACKS_TOOLS), so the iPhone
host stays inside the app, as decided 2026-12-01 (2026-11-26-build-sign-notarize-nightly-4.md). CMUX_NEXT_TOOL_PACKS=1
keeps the old meaning: every default tool, the iPhone host included. CMUX_NEXT_TOOL_PACKS=0 ships the bridge in the app.
