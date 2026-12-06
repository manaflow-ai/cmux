# Tooltips and menu rows show each action's keyboard shortcut as bound now (overrides, cleared keys, chords)

- Section: Keyboard
- Mac sends: none (the Mac's own tooltips and menus read its key bindings)
- Phone: no hover tooltips and no menu bar; its menus are touch menus with no key column
- State: not from a phone
- Notes: Mac-only chrome: it changes how the Mac draws a tooltip's keycap and a menu row's key. The phone has no pointer hover or menu-bar keys to show. Lawrence, 2026-12-04: "make sure that if it has a keyboard shortcut (maybe even a user configured keyboard shortcut), we will render the proper keyboard shortcut". Tests: `ShortcutsShownEverywhereTests`.
