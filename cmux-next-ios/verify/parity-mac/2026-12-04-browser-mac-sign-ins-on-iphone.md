# A Mac browser page opens on the iPhone signed in (the Mac's cookies for its site, with consent per Mac)

- Section: Browser
- Mac sends: hostd `site-data {surface, url, trigger: open_on_iphone|allowed_on_iphone}`, one frame of the tab's site's cookies and storage; `version` lists `site-data-handoff-v1` while Settings > Mobile > Share Cookies and Site Data on iPhone is on, `site-data-switch-v1` once the app reported it
- Phone: Open New Pages defaults to Automatic (since 2026-12-17; On iPhone from 2026-12-04); the page's "Use your sign-in from <Mac>?" alert (Allow, Always Allow, Don't Allow); Settings > Browser > Sign-ins from Macs (Ask, Always Allow, Never Allow per Mac; Remove Sign-ins)
- State: works
- Notes: the Mac's switch is on by default since T45 (2026-12-06) (an approved phone has the Mac app's rights; a value the person set on the Mac stays); off, the page loads signed out with one line saying so; the phone's side verified on the simulator (`BrowserSignInConsentUITests`, `MacSignInConsentTests`); SECURITY.md `site-data`
