# iPhone Use connection: Cable or Bluetooth (`iphoneUse.connection`), with Cable's setup checklist

- Section: Agents
- Mac sends: nothing new over the link. Settings > iPhone Use gets a Connection choice (Automatic, Cable, Bluetooth; the schema row `iphoneUse.connection`, person-only like `iphoneUse.mode`), one line saying which connection the connected iPhone uses and why ("Using Bluetooth: Developer Mode is off."), and both options with what each needs: Cable with its checklist (Xcode installed and opened once, plug in and Trust, Developer Mode, developer tools ready on the iPhone), Bluetooth with its existing line and checklist. `phone.status` (and `ip_status`) reports `connection`
- Phone: no row. Not shown on the iPhone app
- State: not from a phone
- Notes: Mac-side hardware setup: the phone being driven is plugged into the Mac, and every Cable step is done on the Mac (Xcode) or with the Mac at hand (cable, Trust, Developer Mode). The iPhone app has no Mac-settings page to mirror. This supersedes the setup row's "no driver setting": the setting picks the connection, not a driver, and agents may not change it.
