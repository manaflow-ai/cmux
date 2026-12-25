# Classic cmux's Settings window choices come over on the update to cmux 2.0

- Section: Settings
- Mac sends: nothing new; the Mac app reads classic's preferences (UserDefaults) once, after the person accepts the classic import, and writes the matching `cmux-next.json` keys (Rust `import.classic_preferences`, `migrate.classic`)
- Phone: the phone reads the same settings from the Mac it pairs with
- State: not from a phone
- Notes: classic cmux was a Mac app; its preferences exist only on the Mac being updated
