# Screen bar multi-select (Cmd-click, Shift-click; menu, palette and drag act on every selected screen)

- Section: Screens
- Mac sends: one daemon command per selected screen (`close-screen`/`layout.bulk`, `set-screen-pinned`, `set-screen-metadata`, `move-screen`, `create-screen-group`), the same commands as one screen
- Phone: none; the phone shows one screen at a time and has no pointer modifiers
- State: not from a phone
- Notes: Mac-only pointer chrome (Cmd and Shift modifier clicks on the screen bar, as on the tab bar); every action stays reachable one screen at a time on the phone
