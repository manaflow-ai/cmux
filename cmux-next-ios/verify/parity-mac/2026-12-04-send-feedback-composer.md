# Send Feedback composer (email, message, up to 10 images, posted to cmux.com's feedback route)

- Section: Help
- Mac sends: none to the daemon; the Mac app posts `multipart/form-data` to `https://cmux.com/api/feedback` (`web/app/api/feedback/route.ts`), as cmux Classic did
- Phone: Settings > About > Send feedback opens GitHub's issue form, and shaking the phone opens the bug report form with the logs copied
- State: partial
- Notes: The phone reaches the team through GitHub, not through the composer. The same route already serves the phone (`MobileFeedbackRoute.email` in `Packages/iOS/CmuxMobileShellModel`), so a phone composer needs only a SwiftUI form over it; until then the GitHub form stays the phone's path.
