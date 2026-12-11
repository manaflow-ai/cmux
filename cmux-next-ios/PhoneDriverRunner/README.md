# cmux iPhone driver runner (iPhone Use, `xctest` driver)

A UI-test bundle and its host app. cmux installs it on a phone in Developer Mode and runs its one test, which
serves screenshots, touches, keys, hardware buttons and the front app's accessibility tree over USB
([PROTOCOL.md](PROTOCOL.md)). The Mac side is `XCTestIPhoneDriver`
(`Packages/macOS/CmuxNext/Sources/CmuxNextPhone/Drivers/XCTest/`). Design: `plans/cmux-next/iphone-use.md`.

Event synthesis is XCTest's own (`XCSynthesizedEventRecord` and `XCPointerEventPath` through
`XCUIDevice.eventSynthesizer`), called directly so no tap waits for the app to go idle; every XCTest
wait-for-quiescence is switched off in the runner. Private selectors are looked up at run time
(`Runner/PrivateXCTest.m`); one that is missing answers `unsupported` instead of crashing.

## Build, sign, run

```bash
# Unsigned build-for-testing (on a Mac that takes builds; --host runs it there over ssh), then signed here with
# this keychain's Apple Development identity and a team development profile naming each phone.
cmux-next-ios/PhoneDriverRunner/scripts/build.sh --host aziz-other-macbook --device <UDID> [--device <UDID>]
# Start it on one phone and keep it serving (cmux does this itself, with a token):
cmux-next-ios/PhoneDriverRunner/scripts/run.sh <path printed by build.sh> <UDID>
```

On the phone both apps carry the cmux icon in an iPhone with a touch (`AppIcon.icon`, Icon Composer: light,
dark, clear and tinted): the host app is "cmux iPhone Use" and the runner, the one that runs while cmux drives
the phone, "iPhone Use". Xcode makes the runner from its stock XCTRunner template, so `scripts/brand_runner.py`
copies the host's compiled icon and sets the name before `sign.py` signs it. Bundle ids are unchanged.

## One-time setup on a phone

What `readiness` reports, in order (each a sentence in `Localizable.xcstrings`):

1. Connected by cable and paired ("Unlock this iPhone and tap Trust").
2. Developer Mode on (Settings > Privacy & Security > Developer Mode, then restart).
3. The runner built and signed for the phone ("Install the cmux driver for this iPhone").
4. On the first run only, if the phone asks: trust the developer (Settings > General > VPN & Device Management),
   and Settings > Developer > Enable UI Automation with the passcode ("Timed out while enabling automation mode"
   is this one).

## What only a phone proves (measured 2026-12-10, iPhone Duo foldable, iOS 27.2.1, inner display, landscape)

| Step | n | median | p90 |
| --- | --- | --- | --- |
| Cold start (xcodebuild launch to first `hello`) | 20 | 3694 ms | 4363 ms |
| Screenshot (PNG on the phone, scaled to points on the Mac) | 20 | 188 ms | 267 ms |
| Tap (request to the phone confirming delivery) | 20 | 305 ms | 412 ms |
| Type 20 characters (Notes, keyboard up) | 20 | 383 ms | 383 ms |
| Accessibility tree (Settings > About, 409 nodes) | 20 | 160 ms | 163 ms |
| Screen size | 20 | 9 ms | 14 ms |

Findings that shaped the code:

- Touch points must be in the display's native portrait space, with the interface orientation alongside; points
  sent in the landscape app's own space were delivered (ok) but landed elsewhere. The runner converts.
- `XCUIScreen.screens` lists more than one display on the foldable; only the active one can be captured
  ("Cannot screenshot inactive display"); `XCUIScreen.main` follows the active one.
- Plain `delete` and `return` through `typeKey` do nothing on iOS 27; typing the key's character does. Keys with
  modifiers (command-A) go through `typeKey`.
- XCTest records a failed UI step as a test failure, which ends the test; the runner overrides `record(_:)` so it
  becomes the command's error and the runner keeps serving.

Transport on that phone: usbmuxd did not list the foldable (CoreDevice reaches it through its own tunnel), so
every number above went over the CoreDevice tunnel's TCP address, wired. The usbmuxd path is covered by the Mac
tests against a fake usbmuxd and is the first one the driver tries.

Plain keys, verified on the foldable (2026-12-10) with the rebuilt runner in a Notes draft: typing "abc def",
then `key delete` with repeat 2, left "abc d"; `key return` and "Y" gave "abc d\nY"; command-A and `key delete`
emptied the draft.
