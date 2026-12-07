# Settings > Accounts > Delete Account

- Section: Settings
- Mac sends: `cmux.settings.account.delete {confirmation}` after the person opens the panel, types DELETE and approves this Mac's own destructive dialog; the app calls cmux.com's `DELETE /api/account` and signs out
- Phone: Settings > Account > Delete Account ("Delete your cmux account?"), the same route, already shipped for App Review
- State: done
- Notes: both apps delete through the one route and sign out after it; the Mac adds the typed word because its Settings page is a web view
