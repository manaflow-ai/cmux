# Browse the Mac's folders from the iPhone and start a workspace in one (consent per Mac)

- Section: Workspaces
- Mac sends: hostd `folders {op: status|grant|revoke|list}`, one frame (a folder's names, kinds, sizes, dates and locks); `version` lists `folders-v1` while Settings > Mobile > Let iPhones Browse Folders is on, `folders-switch-v1` once the app reported it; `file-preview` serves a granted phone under the same scope
- Phone: New Workspace > Browse Folders…; the first use asks "Allow “cmux” to see folders on “<Mac>”?" (Allow, Don't Allow); the folder browser (Show Hidden Items, locked rows, Open in New Workspace); Settings > Folders on Macs (Allow All Macs; Ask, Allow, Don't Allow per Mac)
- State: works
- Notes: the Mac's Open Folder… panel browses every folder the app can read; the phone gets the same, minus credential and settings trees (`.ssh`, `Library`, …) and minus folders macOS protects unless cmux has Full Disk Access (no privacy prompt from a phone). Don't Allow keeps today's typed-path Open Folder… only. The Mac's switch is on by default and the onboarding page's up-front Allow is off behind a developer switch: both decided by Aziz (iOS owner), 2026-12-04, in the PR's "Decided by Aziz" section. SECURITY.md `folders`; tests `folders_tests.rs`, `MacFolderAccessTests`, `MacFolderBrowsingTests`, `MacFolderAccessUITests`
