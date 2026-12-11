# Create Team in the command palette (Create Team…, `cmux accounts create-team [--name NAME]`)

- Section: Account
- Mac sends: the action `accounts.createTeam`, through Settings > Accounts' own Create Team (`AccountsModel`, the team API's create); a name creates the team and makes it the active team, none opens the new team's name field
- Phone: Settings' team list and onboarding's team step already create a team (`CmuxMobileAuthModel.createTeam(named:)`); the phone has no command palette
- State: works
- Notes: first-time user walkthrough 2026-12-01 (the Mac palette had Invite to Team and Switch Active Team, no Create Team). The phone's own create path is unchanged.
