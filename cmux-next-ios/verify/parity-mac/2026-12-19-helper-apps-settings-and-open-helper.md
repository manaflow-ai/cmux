# Settings > Extensions > Helper Apps lists the sample helper and the added ones, with Open and Remove; the palette's Open Helper… opens one by name

- Section: Panes
- Mac sends: page `cmux.settings.helpers.list` / `.run {action: open|remove, id}`; control socket `remoteLayer.helpers.openable`, `remoteLayer.open {helper}`, `remoteLayer.helpers.remove {helper}`
- Phone: none
- State: not from a phone
- Notes: follows from any-content panes being Mac-only (2026-12-09-any-content-panes.md): a helper is a program on
  the Mac shown in a Mac pane, and the sample ships inside the Mac app. A phone runs no helper and shows no helper
  pane, so it has none to open or list. No phone trust policy changes.
