# iPhone Use setup: the Set Up iPhone guide (Bluetooth onboarding) and the iPhone driver setting (`iphoneUse.driver`)

- Section: Agents
- Mac sends: nothing new over the link. The guide (`phone.setupGuide`, a Mac window) reads the Mac's Bluetooth power and the Bluetooth driver's readiness for the phone; the setting `iphoneUse.driver` (default `bluetooth`; `auto`, `xctest`, `mirroring` for development) lives in the Mac's cmux settings file, kept off the Settings page and set from the palette, `cmux settings set iphoneUse.driver`, or MCP `settings_set`
- Phone: no row. The guide is not shown on the iPhone app
- State: not from a phone
- Notes: The guide's steps are Mac-side or done once with the Mac at hand: Bluetooth on the Mac, the Computer Use helper's Bluetooth permission, a cable and Trust, one Pair tap in the iPhone's Bluetooth settings, and AssistiveTouch. The phone being set up is usually the one holding the app, and the Mac's side (its Bluetooth, the helper's grant, making it connectable) can't be driven from the phone app. The driver setting is hidden in the Mac's own Settings too (development only), so there is nothing to mirror on the phone; if a Mac-settings route over the link lands, `iphoneUse.driver` is agent-settable, not person-only.
