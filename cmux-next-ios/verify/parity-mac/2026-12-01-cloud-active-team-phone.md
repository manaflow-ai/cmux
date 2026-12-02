# Cloud Team on the phone: the Cloud Machines page acts in the team the person chose

- Section: Cloud
- Mac sends: the Cloud relay's token and the create's team are the team `cloud.activeTeam` names (Rust `identity::cloud_team`); `personal`, the default, keeps the install's own team. Switch Active Team writes the setting
- Phone: a team picked in the sidebar is also the team Settings > Cloud Machines lists, creates and acts in (`x-cmux-team` on the phone's own `/v1/read` and `/v1/ops` calls); picking the personal space goes back to the personal team
- State: partial
- Notes: the phone keeps its own choice per account (`cmuxMobile.cloud.activeTeam.<user>`), unset until the person picks a team, so nobody's list changes on update. It is not the Mac's setting: a phone has no route to a Mac's settings without a link, and the two can differ. The page takes the choice when it opens. Supersedes the "missing" row `2026-12-01-cloud-active-team.md`. Not verified on a phone or simulator yet.
