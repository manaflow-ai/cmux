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

A control whose data is not behind a port is left out, not drawn dead. Today that is the `+`
menu, Invite, and the presence dots of every team but the active one (the active team's come from
`MacDirectory`, which lists the active team's Macs). A team whose Macs are unknown draws the
Teams page's row: the name alone.

## Waiting on the ports

The drawer and the Chiefs bar's Mac button are built against small stand-in protocols
(`CmuxSettingsFeature/TeamDrawer/TeamDrawerPorts.swift`, `CmuxChiefsFeature/ChiefsMacMenu.swift`).
They go when these lines are in `CmuxDomain`:

| Port | Line | Lights up |
| --- | --- | --- |
| `Team` | `macsOnline: [Bool]?`, one entry per Mac, nil when unknown | Presence dots on every team's row |
| `SessionService` | `teamsPhase: LoadPhase` | "Loading teams…" and the "No teams yet" state with Create team |
| `SessionService` | `invite(email:to:)` | Invite, and Invite to team in a row's menu |
| `SessionService` | `createTeam(named:)`, `joinTeam(inviteLink:)` | The `+` menu |
| `MacDirectory` | `focusedMacID`, `offersFocus`, `focus(_:)` | The Mac button on the Chiefs tab |

Also not here yet: Change color and icon in a row's menu (it needs the team appearance editor and
a port to save with).

## Try it

| Launch argument | Effect |
| --- | --- |
| `-cmux-drawer YES` | DEBUG. Opens the team drawer at launch. |

With `-cmux-fixture populated` the active team shows five dots (four online); with
`-cmux-fixture empty` it shows "No Macs".

## Where it came from

| Here | The current app (`cmux-next-ios/CmuxMobileKit/Sources`) |
| --- | --- |
| `CmuxAppShell/TeamDrawer/TeamDrawerModel.swift` | `CmuxMobileShell/SidebarContainer.swift` (`SidebarModel`) |
| `CmuxAppShell/TeamDrawer/TeamDrawerController.swift` | `CmuxMobileShell/SidebarContainer.swift` (`SidebarContainerViewController`) |
| `CmuxAppShell/TeamDrawer/TeamDrawerController+Gestures.swift` | The same file's gesture rules |
| `CmuxAppShell/TeamDrawer/TeamDrawerTouches.swift` | The same file's `EdgeSwipePriority`, `TouchDownProbe`, `ScrimView`; `CmuxMobileDesign/RowSwipeActions.swift` (`hasOpenListRow`) |
| `CmuxAppShell/TeamDrawer/TeamDrawerHost.swift` | `SidebarContainer` (the representable); `CmuxMobileShell/Screens.swift` (`SidebarToolbarItem`) |
| `CmuxSettingsFeature/TeamDrawer/TeamDrawer.swift`, `TeamDrawerParts.swift` | `CmuxMobileShell/TeamSidebar.swift`; the invite question in `CmuxMobileShell/RootView.swift`; `ShellModel.switchTeam` |
| `CmuxChiefsFeature/ChiefsMacMenu.swift` | `CmuxMobileChief/ConversationsHome.swift` (`macMenu`) |
