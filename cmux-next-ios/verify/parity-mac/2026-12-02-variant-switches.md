# Variant switches (Debug Settings > Variants, `cmux debug variants`)

- Section: Developer tools
- Mac sends: nothing; app-local tunables `variants.<name>` in the DEV build's debug-tunables.json
- Phone: none
- State: not from a phone
- Notes: a Mac DEV-build developer tool for picking between competing Mac implementations in one build, like Debug Settings itself; it changes no shared state a phone could see or need. An iPhone DEV build would get its own switches if lanes compete there.
