# A fleet Mac: "Allow cmux NIGHTLY to access your microphone?" on an unattended screen (2026-11-30 07:2xZ)

dialog-alarm FIRE on a fleet Mac, 2026-11-30 07:2xZ. Text: "A program running within cmux would like to use your
microphone." That string is the app's own `NSMicrophoneUsageDescription` (`Resources/Info.plist:252`), so the
responsible process was the cmux NIGHTLY app (or a child it is charged for: a terminal shell, a CEF helper).

## Callers in the app that can raise it (`AVCaptureDevice.requestAccess(for: .audio)`)

- Browser: `BrowserSystemCaptureGate` -> `MacSystemCaptureAccess.requestDevice(.microphone)` when a page calls
  `getUserMedia({audio})`.
- Dictation: `SystemDictationAuthorizer.requestMicrophoneAuthorization()` (Home voice dictation, composer).
- Status-only reads (`authorizationStatus`) never prompt: `SystemPermissionProbe`, `PermissionProbe`.

## Status

In progress: matching the 07:2xZ run on that Mac to one caller, then gating it off on fleet/test runs
(fake media device in CI, never a real request), per the handbook rule "a fleet job never touches what macOS
guards" (cmuxterm-hq `docs/handbook/prompt-on-an-unattended-screen.md`).
