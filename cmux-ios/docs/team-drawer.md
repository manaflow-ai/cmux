# The team drawer

The team drawer is the page of teams under the tabs. The menu button at the leading end of each
tab root's bar (or a rightward swipe on a tab root) pushes the tabs aside as a card and shows it.
It switches team, and nothing else: no destinations, no recents.

Two modules make it. The shell owns the container (the card, the pan, the menu button). The
Settings feature owns the page (the teams, Invite), next to its Teams page, whose row it shares.

```mermaid
flowchart TD
    subgraph Shell["CmuxAppShell"]
        Tabs["MainTabs<br/>tab, paths, toast"]
        Model["TeamDrawerModel<br/>open, close, crossfade"]
        Host["TeamDrawerHost<br/>SwiftUI to UIKit"]
        Ctl["TeamDrawerController<br/>card, scrim, spring, rubber band,<br/>Reduce Motion, VoiceOver"]
        Rules["Gestures<br/>Back first, open row actions first,<br/>sideways scrollers first"]
        Button["TeamsBarItem<br/>menu button on each tab root"]
    end
    subgraph Settings["CmuxSettingsFeature / TeamDrawer"]
        Page["TeamDrawer<br/>Teams header, list, Invite"]
        Row["TeamDrawerRow"]
    end
    subgraph DS["CmuxDesignSystem"]
        TeamRow["TeamRow, MacPresenceDots,<br/>TeamAvatar"]
        Tokens["Sizing.sidebarWidth, Radius.sidebarCard,<br/>Motion.drawer, Palette.scrim"]
    end
    subgraph Domain["CmuxDomain"]
        Session([SessionService])
        Macs([MacDirectory])
    end

    Tabs --> Host
    Tabs --> Button --> Model
    Host -- "under" --> Page
    Host -- "card" --> TabView["the three tabs"]
    Host --> Ctl
    Model <--> Ctl
    Ctl --> Rules
    Ctl --> Tokens
    Page --> Row --> TeamRow
    Page --> Session
    Page --> Macs
    Page -- "willSwitch, close, notify" --> Tabs
    Tabs -- "Chiefs root" --> MacMenu["ChiefsMacMenu<br/>(CmuxChiefsFeature)"] --> Macs
    Tabs --> Choice["SharedMacChoice<br/>one Mac choice per team"] --> Macs
```

## How it behaves

| What | Rule |
| --- | --- |
| Width | Three quarters of the screen, between 300 and 360 pt (`Sizing.sidebarWidth`). |
| Card | The tabs, tab bar included, move right by the width: 44 pt continuous corners, a hairline stroke, a shadow, a scrim that fades in. The card does not scale. The drawer slides in from 40 pt behind (parallax). |
| Open | The menu button (`line.3.horizontal`) on each tab root, or a rightward pan on a tab root. |
| Pan | Begins only when it is more sideways than up or down (1.5 to 1). The card follows the finger; past the width it gives a third (rubber band). Let go: open past 40%, or by a flick faster than 300 pt/s in either direction. One tick each time the 40% line is crossed. |
| Close | Pan left anywhere, tap the card, pick a team, or VoiceOver's escape. |
| Back wins | On a pushed page a rightward swipe is the system's Back. The pan never begins there and waits for the pop recognizers. |
| Row actions win | While a list row's swipe actions are open, a rightward swipe closes them and does not open the drawer. No list has leading swipe actions. |
| Sideways scrollers win | A touch inside something that scrolls sideways scrolls it. |
| Reduce Motion | Open and close settle in place, with no slide. A drag still follows the finger. |
| VoiceOver | Closed: the drawer is hidden and out of the tree. Open: the tabs are out of the tree, the card is one "Close teams" button, and focus moves to the drawer. |
| Team switch | A tick, the highlight moves, the drawer closes, the tabs crossfade to the new team's lists, and an open workspace closes. Chiefs and Settings pages stay. |

`MainTabs` keeps its state (the selected tab, the paths) outside the card. `TeamDrawerHost` holds
each side in its own hosting controller, so the card moves as one layer, and hands both their view
again on every update.

## The page

- **Header.** "Teams", 22 pt semibold, at the bar's line. A `+` glass circle (Create team, Join
  with invite link) when the session can do both.
- **Teams.** One 60 pt row each: the avatar, the name (semibold when active), and the team's
  Macs as up to five dots, green online and gray offline, online first, then "+N". "No Macs" when
  the team has none. A long press offers Invite to team and Copy team name.
- **Invite.** A glass capsule at the bottom trailing edge, for the active team, never for the
  personal space. It asks for an email. At accessibility text sizes it is the glyph alone.

With no team to list, the page says which it is: "Loading teams…" under a spinner while the
first read runs (`SessionService.teamsPhase`), or "No teams yet. Create one to share Macs and
workspaces." with a Create team button once it has come back empty. A failed read says neither.

A control is drawn only when the session can do what it promises
(`SessionService.teamCapabilities`): without `.invite` there is no Invite, without `.membership`
no `+` menu and no Create team button. A team whose Macs the session does not know
(`Team.macsOnline` is nil) takes the Mac directory's list when it is the active team, and
otherwise draws its name alone: never "No Macs" about Macs nobody counted.

Not here yet: Change color and icon in a row's menu (it needs the team appearance editor and a
port to save with).

## The Mac button and the shared Mac choice

The Chiefs tab's bar has a Mac button when the directory lets the person choose whose Chiefs show
(`MacDirectory.offersFocus`) and lists more than one Mac. It is `ChiefsMacMenu`
(`CmuxChiefsFeature`), added by the shell before the screen's own compose button: a menu of the
Macs, online first, each with its presence in `MacPresenceWords` (`CmuxFeatureKit`), the focused
one checked. Picking one focuses it (`MacDirectory.focus`).

The Mac picked there and the Mac the Workspaces filter shows are one choice, remembered per
team. `SharedMacChoice` (the shell) keeps it: it copies the Workspaces filter's value per team,
puts the active team's copy back when the team changes, and focuses a Mac the filter picks.

## Try it

| Launch argument | Effect |
| --- | --- |
| `-cmux-drawer YES` | DEBUG. Opens the team drawer at launch. |
| `-cmux-teams 1` | DEBUG, sample data. Keeps the first N sample teams: `1` for one team, `0` for the "No teams yet" state. `-cmux-teams loading` shows the teams still loading. |

On sample data the three teams show every presence case: five Macs with four online, seven Macs
(five dots and "+2"), and "No Macs". Invite, Create team and Join work in memory: an address
without an `@` and a link without a scheme are refused, so the failures can be seen too.

## Where it came from

| Here | The current app (`cmux-next-ios/CmuxMobileKit/Sources`) |
| --- | --- |
| `CmuxAppShell/TeamDrawer/TeamDrawerModel.swift` | `CmuxMobileShell/SidebarContainer.swift` (`SidebarModel`) |
| `CmuxAppShell/TeamDrawer/TeamDrawerController.swift` | `CmuxMobileShell/SidebarContainer.swift` (`SidebarContainerViewController`) |
| `CmuxAppShell/TeamDrawer/TeamDrawerController+Gestures.swift` | The same file's gesture rules |
| `CmuxAppShell/TeamDrawer/TeamDrawerTouches.swift` | The same file's `EdgeSwipePriority`, `TouchDownProbe`, `ScrimView`; `CmuxMobileDesign/RowSwipeActions.swift` (`hasOpenListRow`) |
| `CmuxAppShell/TeamDrawer/TeamDrawerHost.swift` | `SidebarContainer` (the representable); `CmuxMobileShell/Screens.swift` (`SidebarToolbarItem`) |
| `CmuxSettingsFeature/TeamDrawer/TeamDrawer.swift`, `TeamDrawerParts.swift` | `CmuxMobileShell/TeamSidebar.swift`; the invite question in `CmuxMobileShell/RootView.swift`; `ShellModel.switchTeam` |
| `CmuxChiefsFeature/ChiefsMacMenu.swift` | `CmuxMobileChief/ConversationsHome.swift` (`macMenu`, `selectHome`) |
| `CmuxAppShell/SharedMacChoice.swift` | `CmuxMobileModel/MacScope.swift` (`MacFilter`: one choice per team, the same key) |
| `CmuxFeatureKit/MacPresenceWords.swift` | `CmuxMobileModel/RelativeStamp.swift` (`presence(isOnline:lastSeenAt:)`) |
