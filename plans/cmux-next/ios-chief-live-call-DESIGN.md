# iOS: Call Chief, a live voice call

Status: v1 on feat-cmux-next, 2026-10-23. Supersedes the "v3: a realtime audio channel"
item of [ios-action-button-DESIGN.md](ios-action-button-DESIGN.md) for the Call Chief
entry; Record Voice Note for Chief keeps the v1 voice note.

**2026-12-22: calls run in the phone's own call system, and voice only looks and navigates.** See
"The phone's call system" and "What voice may do"; where the text below differs, those win.

## The phone's call system (CallKit)

A Chief call is a phone call to iOS: the system call screen, the Lock Screen, the Dynamic Island,
AirPods, headset and car buttons, hold when another call comes in.

- **One owner.** `SystemCallCoordinator` (`CmuxMobileRealtime`, no CallKit import, tested) holds the
  call. A tap in the app asks the system; the system's answer changes the call. If the system refuses
  to end or mute, the app does it anyway. `CallKitCallProvider` only carries requests across.
- **No call system, still a call.** When iOS refuses the call, it runs in the app as before.
- **Audio.** iOS activates and deactivates the audio session (`ChiefCallAudio`: WebRTC manual audio,
  category set, never activated by the app). The speaker is the default only for a call started in the
  app with nothing connected: AirPods, headphones, a car and a hearing aid keep the sound, and a call
  answered from the Lock Screen starts at the ear.
- **Not in Recents**: a Chief is not a phone number, and a call back from there has no context.

**Chief calls you** (Settings → Chief Calls → Calls from Chief, off by default). When an agent asks a
question or needs permission and cmux is not in front, Chief rings: once per wait, at most every 5
minutes, never over another call, silent in a Focus, 30 seconds. Answering on the Mac stops it.
Turning it on asks for the microphone, because a Lock Screen can't. Two routes:

| The app is | What rings |
| --- | --- |
| Running (in front of nothing, just left, or on another call) | `ChiefIncomingCalls` watches the agents the app shows. |
| Suspended or closed | A VoIP push from the mobile Worker (PROTOCOL.md, "Ringing the phone"). Needs a build signed for push and `VOIP_PUSH_ENABLED`; off in every environment. |

A push that finds the app closed is reported to iOS and ended at once, not rung: the account, its Chief
and the key are only there once a signed-in screen has loaded. A suspended app has them and rings.
Signing out turns Calls from Chief off.

DEV builds are not signed for push and Release builds carry no voice (`VoiceBuild`), so today no build
rings after iOS suspends the app. Settings says so.

**Chief speaks on a call.** It is the one place it does: at the Lock Screen, in the shower or with
AirPods in there is nothing to read. It speaks first, in one sentence (why it called, or hello). No
speech anywhere else in the app.

## What voice may do

Aziz, 2026-12-22: voice may only navigate, open, show and scroll, never close, delete, merge or
message. The model's tools are the whole of what a spoken word can cause, so the rule is the list:
`read_chief_messages`, `list_workspaces`, `list_needs_attention`, `open_workspace`, `open_screen`,
`end_call`. `send_to_chief` is gone. Asked for more, Chief says it can't from a call and offers to
open the right screen. Opening something minimizes the call to its pill.

## What the user gets

Call Chief starts a live, two-way voice call with Chief from the iPhone app.

| Entry point | Result |
| --- | --- |
| Chief info, Call quick action (the conversation header's avatar or name opens it) | Call. The header's trailing slot stays Invite to cmux. |
| Home, Chief row or tile, long-press menu | "Call Chief". |
| Action Button, Siri, Shortcuts ("Call Chief") | Call; pressed again with the call on screen, hangs up; a minimized call comes back. |
| No OpenAI API key for this account | Every entry opens Settings → Chief Calls instead. |

On the call:

- Chief's voice answers at once, and the user can talk over it (barge-in). Semantic VAD
  lets the user finish a thought. A tap on Chief's avatar also stops it.
- Live captions for both sides; what Chief did shows as green chips ("Opened api",
  "Checked workspaces", "New message from Chief").
- Controls: Mute, Speaker (on by default, like a voice assistant; off is the earpiece),
  Keyboard (type a turn instead of speaking), End. The chevron minimizes the call to a green
  pill over the app; it keeps running, in the background and with the screen locked
  (`UIBackgroundModes: audio`).
- A phone call puts the call on hold (microphone off, Chief quiet) until it gives the audio back;
  what Chief's agent replied meanwhile is said then.
- iOS may leave the call held when the other one ends: the app then takes it off hold itself, and
  the call screen has Resume. What the hold cut off, Chief says when the call is back.
- Failures say what happened and what to do: a refused key or a model the key can't use
  (Open Settings), no credit (Try Again after topping up), no network or a dropped call
  (Try Again), microphone off (Open Settings, the system app).

## How Chief works on a call

The voice model is Chief's voice and front desk; Chief's agent on the Mac (or in cmux
Cloud) still does the work. The model gets Chief's persona and a briefing (Chief's status,
the last 8 Chief chat messages, up to 15 workspaces, up to 10 items waiting on the user)
and six tools:

| Tool | What it does |
| --- | --- |
| `read_chief_messages(count)` | The newest Chief chat messages. |
| `list_workspaces()` | Workspaces with Mac, folder, branch and each agent's state. |
| `list_needs_attention()` | Open questions and permission requests, recent finishes and failures. |
| `open_workspace(name)` | Shows the workspace, at the waiting agent when there is one. Two matches: asks which. |
| `open_screen(screen)` | Shows Chief, Workspaces or Settings. |
| `end_call()` | Hangs up after the goodbye plays. |

When Chief's agent replies in the chat during the call, the reply goes into the call as a
system message ("Chief replied: …") and the voice summarizes it as soon as the user isn't
talking and no response is running. The call can't approve permissions or answer agents'
questions: that stays a signed, on-screen action (trust policy, #13742).

## API, transport and model

- OpenAI Realtime API (GA), model `gpt-realtime-2.1` by default, `gpt-realtime-2.1-mini`
  selectable (Settings → Chief Calls → Model); voices Marin (default), Cedar and the other
  eight.
- Transport: WebRTC. The phone creates an offer (microphone track, `oai-events` data channel)
  and posts it with the session config to `POST /v1/realtime/calls` (multipart `sdp` +
  `session`), with the user's key; OpenAI's answer SDP completes the connection. Audio is
  Opus over SRTP with libwebrtc's voice processing (echo cancellation, so the speaker works);
  events are JSON on the data channel. libwebrtc is the stasel M154 build CmuxVNCWebRTC pins.
- Input transcription for the captions: `gpt-live-transcribe`; if a session refuses it, the
  call reconnects once with `gpt-4o-mini-transcribe`.
- `OpenAI-Safety-Identifier`: a SHA-256 of the cmux account id, never the id.
- Why not GPT-Live (`gpt-live-1`, Sep 2026): its sessions take no function tools directly
  (tools run in a delegated Responses backend or on the client after a bare
  `session.delegation.created`), there is no typed user turn, and Responses delegation had an
  open 403 bug report. Chief needs app-side tools and typed turns; Realtime has both. Revisit
  when GPT-Live gains direct function tools.

## Key handling

- The key is the user's own; calls bill their OpenAI account (the page says so).
- Keychain, generic password, service `dev.cmux.mobile.openai-api-key`, account = the cmux
  user id, `AfterFirstUnlockThisDeviceOnly` (no sync, no restore to another device). A second
  cmux account on the same phone never uses the first one's key.
- Adding a key checks it with `GET /v1/models/<model>` first; a refused (401) or malformed key
  is never stored. Offline, the key is stored unchecked and the call reports problems.
- The key leaves the phone only in the Authorization header of the two requests above. It is
  read from the Keychain per call and shown only masked (`sk-…1234`).

## Code

| Where | What |
| --- | --- |
| `CmuxMobileKit/Sources/CmuxMobileRealtime` (Foundation + Security, tested on macOS) | Realtime events, session config and instructions, tools, `VoiceCallSession` (the call's state machine), `RealtimeCallsAPI`, the Keychain key and `OpenAIKeyModel`, preferences. |
| `CmuxMobileVoice` | `WebRTCVoiceCallLink`, `ChiefCallToolbox` (Chief, workspaces, Feed), `ChiefLiveCall` (one call at a time, mic permission, Chief reply watch), `LiveCallScreen` and the pill, strings (21 languages). DEBUG: `ScriptedVoiceCallLink`. |
| `CmuxMobileChief` | `ChiefCallLauncher` (every entry point), Chief info's Call, Home's menu item. |
| `CmuxMobileSettings` | Settings → Chief Calls (`ChiefCallsPage`). |
| `CmuxMobileShell` | Hosts the call (cover, pill) and routes a missing key to Settings. |
| App | `CallChiefIntent` → the launcher. |

Tests: `CmuxMobileRealtimeTests` drive `VoiceCallSession` through a fake link with the API's
own event JSON (captions, barge-in, the tool loop, end_call after the goodbye, Chief replies
held while the user talks, mute and hold, a dropped call, the transcription fallback) and the
HTTP mapping. Live verification: `cmux-next-ios/verify/chief_call_live.py`.

## DEBUG hooks (not in Release, Production or TestFlight)

- `CMUX_MOBILE_CALL_DEMO=1|hold`: a scripted call through the real session, tools and screen
  (the Realtime API's event shapes), for simulator recordings without a key or microphone.
- A Simulator has no phone app, so its CallKit ends every call at once. `SimulatorCallProvider`
  grants the app's requests there instead; it rings nothing and draws nothing. Ringing, the Lock
  Screen, the Dynamic Island and AirPods are checked on an iPhone.
  `-chiefCall.simulatorCallKit YES` runs the Simulator's own CallKit, to check a newer one.
- `CMUX_MOBILE_CALL_SEED_KEY=<key>`: stores that key unchecked, for simulator runs of the real
  path.

## Not in v1

- A call summary posted to the Chief chat at hang-up.
- Server-minted ephemeral keys (a cmux-paid voice backend instead of the user's key).
