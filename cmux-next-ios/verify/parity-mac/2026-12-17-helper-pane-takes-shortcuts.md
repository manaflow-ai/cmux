# A helper app in a pane may take cmux's keyboard shortcuts, when the person allows it

- Section: Panes
- Mac sends: control socket `remoteLayer.helpers.allowShortcuts {helper}` (shows a card only a person's click
  answers), `remoteLayer.helpers.revokeShortcuts {helper}`
- Phone: none
- State: not from a phone
- Notes: this is about which program gets the Mac keyboard's Command shortcuts while a helper pane has the
  keyboard, and the pane itself is not shown on a phone (2026-12-09-any-content-panes.md: a context id names a
  layer tree only inside one Mac's window server). Off by default; Option-Command-Return always gives the
  shortcuts back to cmux.
