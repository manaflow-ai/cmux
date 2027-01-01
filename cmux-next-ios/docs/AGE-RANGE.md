# Age range (California's age signal law)

From 2027-01-01 California's Digital Age Assurance Act (AB 1043 as amended by AB 1856, Civil Code 1798.500 to
1798.505) has an app's developer ask the operating system for a signal of the user's age range when the app is
downloaded and launched. On iPhone the signal is Apple's
[Declared Age Range](https://developer.apple.com/documentation/declaredagerange). This page is what the app does
with it. It is an engineering record, not legal advice.

## What the app does

cmux is not for children: its [Terms of Service](https://cmux.com/terms-of-service) require 18. The app draws that
one line and no other, so it asks with one age gate (18) and learns nothing narrower than it needs.

| iOS says | The app |
|---|---|
| No age law applies (`isEligibleForAgeFeatures` false), or iOS is older than 26.2 | Never asks. Unchanged. |
| 18 or older | Unchanged. |
| Under 13, 13 to 15, 16 to 17, or any range that ends at 18 or below | Closed: "You need to be 18 to use cmux", and the account is signed out on this device (no pushes, links, shortcuts or live data). Check Again asks iOS again. |
| Declined, no range, or a range that spans 18 | **Unknown**, never taken as 18 or older. The app works, as it does for anyone whose age it does not know. |
| An error (offline, no Apple Account) | Unknown, nothing stored; asked again the next time the app comes to the front. |

- The closed screen says why and links the Terms. It never says how or where to change the range: 1798.501(d)(1)(B)
  forbids prompting the person to change their age information. Check Again only asks iOS for the current signal,
  which 1798.504(i) allows.
- An adults-only feature, if one is ever added, must need `AgeSignal.adult`, not "not a minor".
- A closed app opens only on a shared range of 18 or older. Declining, an error or leaving the state does not open it.
- `isEligibleForAgeFeatures` is always asked first. The Act forbids asking for a signal where no law requires it.

## When it asks

When the app is in front, drawn and unlocked: on the first launch of a new install, and on the first launch of the
update for people who already had the app (1798.502(b) gives installs from before 2027-01-01 until 2027-07-01; a
download from 2027-01-01 on has no grace period, 1798.501(d)(1)(A)). An answer stands for 90
days, or until iOS is updated, since an iOS update can bring a region's support. California needs iOS 27.3. Apple
shares the range without a question for Apple Accounts created from 2027-01-01; other accounts can be asked and can
decline.

## Privacy

The range stays on the device. `AgeGate` keeps only when it asked, the iOS version and whether the app is closed, in
`Application Support/age-gate.json`, outside backups. Nothing is logged or sent to cmux, Axiom, Sentry or anyone else
(`tests/test_ios_age_range_private.py`), so the privacy manifest and the App Store privacy label do not change.

## Code

`AgeGate` (policy, `CmuxMobileShell`), `AgeRangeSystem` (the only caller of Apple's API), `UnderageView`
(`CmuxMobileOnboarding`), and `RootView`, which puts the closed screen before every other destination.

## Capability

`com.apple.developer.declared-age-range` is in every distribution entitlements file. The capability is turned on by
hand at developer.apple.com (Certificates, Identifiers & Profiles > Identifiers > the App ID > Declared Age Range);
the App Store Connect API has no type for it. Turning it on invalidates the App ID's profiles: regenerate them.

`scripts/testflight-build.sh` reads the profile. Without the capability it refuses a build App Review may take
(`--config AppStore`, `--submittable`), and signs any other build without the key, with a warning.

## Trying it

- **Every state, any DEBUG build:** Settings > Developer > Switches > Age Range, or
  `cmux-next-ios/scripts/switch.sh --tag TAG set age.signal under-13` (`not-eligible`, `under-13`, `13-15`, `16-17`,
  `18-plus`, `declined`, `unknown`, `error`; `system` is iOS itself). A range under 18 signs the build out.
- **Apple's own answers:** a build signed with a profile that has the capability, on a device in Developer Mode with a
  Sandbox Apple Account ([Testing age assurance in sandbox](https://developer.apple.com/documentation/storekit/testing-age-assurance-in-sandbox)).
  Hand-installed builds use the team's wildcard profile, which cannot carry the capability, so there iOS never answers.
