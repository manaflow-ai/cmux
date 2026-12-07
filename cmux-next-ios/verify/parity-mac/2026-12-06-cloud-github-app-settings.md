# Settings > Cloud: GitHub App row, Share GitHub login off by default, App repositories in the folder picker

- Section: Settings > Cloud > Cloud Workspaces; the composer's folder menu (Add project > GitHub)
- Mac sends: `cmux.settings.accounts.run` `githubConnect` / `githubReconfigure` (the Accounts GitHub card's gestures); `github.status` / `github.repos.list` / `github.connect` for the folder menu
- Phone: not from a phone for the GitHub App install itself (GitHub's install page opens on the Mac); the `cloud.useMyGitHubLogin` default is a settings-schema default, so the phone reads the same value
- State: partial
- Notes: cmux#76200. The default change needs nothing of the phone. A phone row that shows the App's status and opens its install page in the phone's browser is a follow-up.
