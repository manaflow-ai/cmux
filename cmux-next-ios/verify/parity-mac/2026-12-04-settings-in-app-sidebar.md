# Open Settings In > Sidebar: Settings' sections take the app sidebar's column, with Back to App (prototype)

- Section: Settings
- Mac sends: nothing new to the daemon; `window.settingsPresentation` "sidebar" is a cmux-next.json key read by the app (`WindowController.applySettingsSidebar`), and Back to App is the Settings page's own `cmux.settings.leave`
- Phone: —
- State: not from a phone
- Notes: cmux#74454; The Mac window's sidebar column and traffic lights' row; the iPhone app keeps its own chrome, and its Settings is already a full-screen navigation stack. The key stays settable over `cmux settings` like any setting.
