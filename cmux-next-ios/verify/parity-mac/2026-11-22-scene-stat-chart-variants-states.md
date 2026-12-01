# Scene `Stat` and `Chart` nodes, and `.variant(...)` with `.state(...)` on every finished component (RFD 0009 slice 4)

- Section: Workspaces
- Mac sends: none: the daemon's app supervisor streams the scene to the Mac (`apps-scene`), drawn by webviews' scene renderer and the AppKit one
- Phone: —
- State: not from a phone
- Notes: cmux#50232. The phone draws no app scenes (as the customize app kit row in `../parity-mac.md`), so it has no renderer to add these nodes, variants or states to. A phone scene renderer would take them with the rest; the contract is cmux-tui `design_components.rs`.
