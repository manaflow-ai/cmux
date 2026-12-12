# iPhone Use setup: the Set Up iPhone Use guide and the iPhone driver setting (`iphoneUse.driver`)

- Section: Agents
- Mac sends: nothing new over the link. The guide (`phone.setupGuide`, a Mac window) reads the Mac's real-iPhone drivers' readiness; the setting `iphoneUse.driver` (`auto`, `xctest`, `bluetooth`, `mirroring`) lives in the Mac's cmux settings file, set from the guide's Use This, Settings, the palette, `cmux settings set iphoneUse.driver`, or MCP `settings_set`
- Phone: no row. The guide is not shown on the iPhone app
- State: not from a phone
- Notes: The guide's steps are Mac-hardware setup: a cable to the Mac, macOS privacy grants for cmux Remote, iPhone Mirroring on the Mac, Bluetooth pairing with the Mac, and installing the driver app from the Mac with Xcode. None of them can be done from the phone app, and the phone being set up is usually the one holding the app. The driver setting could be read and changed from the phone if the iPhone app read and wrote the Mac's settings, but it does not today: the iPhone app's Settings has only its own settings and each Mac's notifications (`CmuxMobileSettings/SettingsPages.swift`), and there is no `settings.get`/`settings.set` route over the link. When a Mac-settings route lands, `iphoneUse.driver` is agent-settable (not person-only), so it can be offered there as a plain choice row.
