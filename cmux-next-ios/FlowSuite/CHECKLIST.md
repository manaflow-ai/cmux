# iOS checks that still need a person

From Aziz's iOS notes and the App Store readiness pass in cmuxterm-hq. Everything else from those
notes runs from `flows.json`. Each item says why it is not a test yet.

| Check | Who | Why it is not automated |
| --- | --- | --- |
| Expired or revoked session at launch, on a real iPhone: the banner offers Sign in, sign-out takes at most 3 s | Aziz | Needs a real account whose session the server revoked; the simulator path is covered by `launch-session-restore` (AuthCoordinatorTeamScopeRecoveryTests) |
| Offline launch on a real iPhone: "Waiting for a connection…", then Couldn't load with Retry | Aziz | Needs the device's own radios off; the simulator shares the Mac's network, so a sim run would not prove it |
| App Store screenshots, iPhone and iPad, into `AppStoreReview/screenshots/en-US/` | Aziz; design-propose (cmuxterm-hq docs/design/design-propose.md) picks the shots | The capture suites run (AllUIStates*CaptureUITests), but choosing and approving the shots is a taste call and goes out to Apple |
| Signed-in run of the real App Review demo account, no Mac | a holder of the demo account's credentials | Uses the live demo account's credentials, which CI does not hold; the mock-Chief path runs in AppReviewGateUITests |
| Server revokes the Sign in with Apple token on Delete Account | a person with Apple Developer account access | Server-side and Apple-side; the app's ask-and-cancel is tested (AccountDeletionAppStoreUITests) |
| Tagged Mac + iPhone pairing is dogfood-ready: Mac `auth status` matches the launcher's account, phone reports `trusted-paired` and a usable RPC session | the person reloading the phone | Needs a physical iPhone and a signed build on the developer's Mac; signing never happens on the fleet |
| Toasts unified on CmuxMobileToast | Aziz | Open design work (a visible change with gallery variants), not a pass or fail check yet |
| A pull on a composer bar called off (down, back up, let go): the keyboard and the bar come back up together, in Chief, the agent chat and the terminal | Aziz | XCUITest's press-drag-hold sends no moves while it holds, so UIKit reads a downward speed at the lift and finishes the dismissal; paths synthesized with XCTest's event records reached the bar as one swipe. The drag, the let-go and the flick run in `composer-pull-follows-finger` (ComposerPullDownFramesUITests) |
| Display pacing of a composer pull on a phone: no hitch while the bar follows the finger, in the empty Chief chat in light mode and in a terminal streaming output | Aziz | Open (2026-12-16): on the iOS 27.2 simulator the empty Chief chat in light mode loses about 25 frames at the same pull depth, and the terminal demo's output costs frames while the keyboard moves; the keyboard's hide loses 3 to 9 frames in UIKit. ComposerPullDownFramesUITests records every skipped frame and fails on them with `CMUX_COMPOSER_PULL_STRICT=1` (`TEST_RUNNER_CMUX_COMPOSER_PULL_STRICT=1` for xcodebuild); by default they are expected failures |
