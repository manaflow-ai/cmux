# A helper app in a pane uses cmux (the control socket and CLI), at the level the person gave it

- Section: Panes
- Mac sends: control socket `remoteLayer.helpers.access {helper, access?}`; a helper's own calls on the control socket
- Phone: none
- State: not from a phone
- Notes: an exception that follows from any-content panes being Mac-only (2026-12-09-any-content-panes.md): the
  helper is a process on the Mac, known to the control socket by the kernel's pid, and the level is given by a
  click on the Mac's card. A phone runs no helper and adds none, so it has nothing to give a level to. No phone
  trust policy changes: what an approved phone may do is unchanged.
