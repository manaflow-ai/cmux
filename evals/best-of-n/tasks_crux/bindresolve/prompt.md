Fix `Resolver.feed` in `bindresolve.py`, the terminal's key-binding resolver.

Bug report: "I bound `ctrl+k ctrl+s` to save and `ctrl+k` alone to clear. Pressing ctrl+k clears at once, so the
chord can never be typed. And with a pane-scoped `ctrl+k ctrl+s`, the global one still wins."

Contract (`Resolver(bindings)` takes `(scope, keys, action)` tuples: `scope` is `"global"` or `"pane"`, `keys` is a
space-separated sequence like `"ctrl+k ctrl+s"`; `feed(key, scope)` is called per key press with the scope that has
focus and returns a list of actions to run, possibly empty):
- Key names are normalized before comparing: case-insensitive, and modifiers in any order mean the same key
  (`Shift+Ctrl+A` == `ctrl+shift+a`). Modifiers are `ctrl`, `alt`, `shift`, `cmd`.
- Bindings visible for a press are those of the focused scope plus the global ones. When both scopes bind the same
  sequence, the pane binding wins. When one scope binds a sequence twice, the later binding wins.
- When the keys pressed so far exactly match a visible binding AND are a strict prefix of another visible binding,
  the resolver waits (returns `[]`) for the next key.
- While waiting: if the next key continues to a longer binding's prefix or exact match, keep going as above. If it
  does not, the pending exact match (the longest exact match among the keys pending) runs first, then the keys after
  that match are resolved again from scratch, the new key included. So with `a b c` and `a` bound, the keys `a b x`
  return `[action of a]` and then whatever `b x` resolves to.
- `flush()` (the chord timeout) runs the pending exact match, if any, and resolves the rest the same way; with no
  pending match it drops the pending keys. Keys that match nothing are dropped silently.
- An action of `None` unbinds: a pane binding `("pane", keys, None)` hides the global binding of the same sequence
  while the pane scope has focus, and a `None` binding counts as no binding at all, both for running and for
  waiting (a sequence bound only to `None` is never an exact match and never makes a shorter binding wait).
- Pending keys belong to the scope they were pressed in. When `feed` is called with a different scope than the
  pending keys', the pending keys are first resolved as by `flush()` in their own scope, then the new key is fed in
  the new scope; the actions of both are returned, in that order.
- Keep the public API as it is.
