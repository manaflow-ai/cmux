# Open Typed Addresses off: a URL typed on the New Tab page is the agent's prompt (`tabs.newTabOpensAddresses`)

- Section: New Tab
- Mac sends: nothing new (the web New Tab page reads the setting from its page context)
- Phone: the phone's New Tab screen does not read the setting yet; a typed URL still offers to open it
- State: missing
- Notes: the setting itself syncs through `settings.set` like every row; the phone's composer needs the same check
