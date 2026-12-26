# Allow my signed-in browsers (Settings > Devices)

- Section: Access
- Mac sends: `_acpmux/machine_consent_set {surface: signedInBrowsers, granted}` on the Mac's own person-proven local connection, after Touch ID or the login password
- Phone: nothing yet: it neither shows nor changes a Mac's `signedInBrowsers`
- State: missing
- Notes: the consent is the Mac's own; acpmux takes it only from that Mac's local app or an administrator there, so a phone switch needs a route for it first. An iPhone hosts no session a browser could open
