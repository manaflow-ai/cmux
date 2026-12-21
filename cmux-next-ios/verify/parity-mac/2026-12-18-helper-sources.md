# Require Developer ID signing for pane helpers

- Section: Panes
- Mac sends: the Mac checks the signature and seal on launch or attachment, using `helpers.allowedSources`
- Phone: none
- State: not from a phone
- Notes: like the helper access level, this rule applies to processes running in Mac-only remote layer panes.
  An approved phone has the same rights as before.
