# CmuxSessionFeature and CmuxSettingsFeature

## Session: before the tabs

```mermaid
stateDiagram-v2
    [*] --> Launch: LaunchScreen (the launch image, redrawn)
    Launch --> Welcome: no saved session
    Welcome --> Welcome: 2.4 s intro, once per launch
    Welcome --> Provider: Continue with Apple / Google / GitHub
    Welcome --> Email: Continue with email
    Email --> Code: address sent
    Code --> Email: Use a different email
    Code --> [*]: six digits accepted
    Provider --> [*]: signed in
    Provider --> Welcome: cancelled or failed (alert)
```

| File | Job |
| --- | --- |
| `WelcomeScreen`, `WelcomeGlide`, `WelcomeArt`, `WelcomeIntroClock`, `IntroEase` | The wordmark intro: the launch mark dissolves, the cursor types "cmux", the buttons come up from 35%. One clock per process, so a rebuilt view picks the intro up where it is. Reduce Motion crossfades. |
| `SignInButtons` | One button per `SessionService.methods`, with its glyph. |
| `EmailSignInSheet`, `EmailCodeStep`, `CodeBoxes` | Address, then six boxes with paste, auto-advance, shake on a wrong code, and resend after a countdown. |
| `LaunchScreen` | The first frame, identical to the launch screen, so the hand-off shows no change. |

Everything goes through `SessionService`. The feature never sees a token or a provider SDK.

## Settings

```mermaid
flowchart TD
    Root["SettingsScreen"]
    Account["AccountScreen"]
    Teams["TeamsScreen<br/>switch team"]
    Devices["MacsScreen<br/>every link state, remove"]
    Appearance["AppearanceTiles<br/>Light / Dark / System"]
    About["AboutPages<br/>version, Copy Logs, acknowledgements"]
    Prefs["SettingsPreferences<br/>UserDefaults"]
    S(["SessionService"])
    M(["MacDirectory"])
    B["BuildInfo"]

    Root --> Account & Teams & Devices & Appearance & About
    Account & Teams --> S
    Devices --> M
    Appearance --> Prefs
    About --> B
    Root -- "Sign Out (confirmed)" --> S
```

- **A row exists only when it is real.** Settings for features the app does not have yet (calls,
  terminal, browser, composer) are left out, not shown disabled.
- **Preferences change behavior that exists.** Haptic feedback is read by the design system's
  `Haptics`; the appearance choice is applied at the app's root, so it holds from the first frame.
- **Devices is a list that can grow**, so it is a `PagedList` like every other.
- **Destructive actions confirm**, and say what they do in the button ("Sign Out", "Remove").
