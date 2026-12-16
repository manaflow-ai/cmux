# Call your Chief on the phone (2026-12-15)

Ask (Aziz): "build end to end a way to talk to a user's Chief via a real phone call. Each user's Chief has a phone
number; calling it connects to their Chief by voice (realtime speech in/out, Chief's own memory/tools via the user's
Mac) ... If the user's Mac is not connected, an automated message says the Mac isn't available (and offers e.g. a
voicemail/text to deliver later)." No paid telephony or voice provider is signed up for, bought or used: everything
runs against a signed local carrier simulator, and the live provider adapter stays off until its secrets exist.

## 1. The model (from Dot's "Call Dot", roadmap 2652/2744)

Dot's Talk keeps the voice on the owner's Mac. A voice front answers small talk itself; everything about the owner
(memory, earlier chats, tasks) is handed to the agent as a run of the chat (`ask_dot`). The voice says each step as
a fixed phrase for its kind, never its arguments, and the gist of the answer when it ends; both sides of the call are
written into the chat as it happens; a task started by voice waits for a tap on a screen before it sends, posts,
publishes or deletes (a spoken yes is never a yes); a session ends on hang-up, after idle minutes and at a maximum
length; one session at a time. A call to a Chief's number is the same thing with the phone network as the
microphone:

- **The Mac answers.** The call's audio reaches the user's Mac, and the Chief there (its memory, tools, engine)
  answers. The cloud only routes: it checks the caller, finds the Mac, relays audio frames, keeps voicemail for an
  offline Mac. It never runs the Chief, never transcribes, never keeps call audio of a live call.
- **What is said is the Chief conversation.** Each settled caller line is a `message.send` into the owner's local
  Chief conversation with part metadata `via: "call"`; the Chief's reply text is spoken. The chat holds the whole
  call afterwards on the Mac and the phone.
- **Risky asks wait for a tap.** Caller ID can be forged, so a call has the authority of a text from a plain-SMS
  sender (home-messaging.md section 19, "Forged sender numbers"): the Chief may read and answer; anything the
  confirmation rule calls risky (destructive, money, send-external, access, irreversible) waits for the owner's tap
  in the cmux app on the Mac or iPhone, at every confirm level. The voice says "I've put that in the app for you
  to approve." Never a spoken PIN or a spoken yes.

## 2. Pieces and where they live

| Piece | Where | Language |
| --- | --- | --- |
| Number, owner, voicemail state; webhooks; call room | `cmux-next-ios/backend` (mobile-api; not a `cloud-backend-paths` path) | TypeScript (Worker) |
| Carrier adapter: `sim` (default) and `twilio` (off without secrets) | `cmux-next-ios/backend/src/chief-phone/` | TypeScript |
| Mac call bridge: media frames, VAD, barge-in, STT, TTS, Chief turns | `cmux-next-ios/rust/crates/cmux-mobile-host/src/chief_phone/` (hostd) | Rust |
| Wire types (`chief_call` signal, media frames) | `cmux-next-ios/rust/crates/cmux-mobile-link/src/signaling.rs`, `PROTOCOL.md` | Rust, doc |
| iPhone settings: Settings → Chief → Phone Number | `CmuxMobileKit/Sources/CmuxMobileSettings` | SwiftUI |
| Mac settings card `chiefPhone` (Chief category) | `webviews/src/pages/settings/` + one Swift op handler | React, Swift glue |
| Carrier simulator (a fake phone network that signs like the provider) | `cmux-next-ios/backend/scripts/chief-phone-sim/` | TypeScript (bun) |

## 3. Wire contract (PROTOCOL.md "Chief phone", API 0.22.0, capability `chief-phone-v1`)

### 3.1 App routes (bearer, as `/v1/me/*`)

- `GET /v1/me/chief-phone` →
  `{configured, provider:"sim"|"twilio"|null, state:"off"|"provisioning"|"active"|"paused", number:string|null,
  owner:{number_masked, verified:boolean}|null, verify:{code, expires_at}|null, mac:{online, reason|null},
  voicemail:{waiting:number}, recent:[{id, at, kind:"answered"|"voicemail"|"refused"|"missed", seconds}]}`.
  `configured:false` when no carrier is set up (the pages say calls aren't set up; nothing else works).
- `POST /v1/me/chief-phone/number {area_code?}` → the state with `state:"active"`, number in E.164. One number per
  user. `409 chief_phone.has_number`, `503 chief_phone.not_configured`, `429 rate_limited` (3 provisions a day).
- `DELETE /v1/me/chief-phone/number` → releases the number at the carrier and clears owner, voicemail, recent.
- `PUT /v1/me/chief-phone {enabled:boolean}` → pause (calls get the "not taking calls" line) or resume.
- `POST /v1/me/chief-phone/owner {number}` → `{verify:{code, expires_at}}`: a 6-digit code (10 min, 5 tries, 3 starts
  an hour). Verification finishes when the owner **calls the Chief's number from that phone and types the code**.
  Proves both the caller ID and the signed-in app, costs no outbound call or text.
- `DELETE /v1/me/chief-phone/owner`.
- `GET /v1/me/chief-phone/voicemails` → `[{id, at, seconds, from_masked}]`; `GET .../voicemails/:id/audio` → WAV
  (8 kHz mono, 16-bit); `DELETE .../voicemails/:id` (the Mac deletes each after it reached the Chief).

### 3.2 Carrier webhooks (no bearer; each one checks the carrier signature first)

Signature: `X-Twilio-Signature` = base64(HMAC-SHA1(auth token, full URL + sorted form `key+value` pairs)). The
simulator signs the same way with `CHIEF_PHONE_SIM_KEY`, so both carriers take one code path. A bad or missing
signature is `403` with no body. Every answer is TwiML.

- `POST /v1/chief-phone/hooks/voice` (`To`, `From`, `CallSid`): finds the user by `To`.
  1. Unknown number, paused, or no owner: a fixed line, `<Hangup/>`. Never the owner's name or the Chief's name.
  2. Owner verify pending and `From` is the number being verified: `<Gather numDigits=6 action=hooks/verify>`.
  3. `From` is not the verified owner: "This number only takes calls from its owner." `<Hangup/>`. Counted per
     caller (5 a day get the line, then a silent `<Reject/>`).
  4. Mac offline (TeamHub presence): "Your Mac isn't available right now, so Chief can't pick up. Leave a message
     after the tone and Chief will get it when your Mac is back." `<Record maxLength=120 playBeep action=hooks/voicemail>`.
  5. Mac online: `<Connect action=hooks/after><Stream url="wss://…/v1/chief-phone/calls/<id>/media?t=<token>"/></Connect>`,
     and TeamHub sends the Mac `{"type":"chief_call", ...}` at once (below).
- `POST /v1/chief-phone/hooks/verify` (`Digits`): right code → "Your phone is verified. You can call Chief now."; wrong →
  try again until 5 tries.
- `POST /v1/chief-phone/hooks/after`: the stream ended. If the Mac never joined (5 s) or dropped before answering,
  it goes to step 4 (voicemail); otherwise `<Hangup/>`.
- `POST /v1/chief-phone/hooks/voicemail` (`RecordingUrl`, `RecordingDuration`): keeps the recording (sim: the body;
  twilio: fetched with the account's auth), queues it for the Mac, says "Got it. Goodbye." `<Hangup/>`.

### 3.3 The call room (`ChiefCallRoom` Durable Object, one per call)

- Carrier side: `GET /v1/chief-phone/calls/:id/media?t=` (WebSocket; the token is single-use, 60 s, HMAC over call
  id). Frames are the carrier's media-stream JSON: `connected`, `start {streamSid, mediaFormat}`, `media
  {payload: base64 μ-law 8 kHz, 20 ms}`, `dtmf`, `mark`, `stop`.
- Mac side: `GET /v1/chief-phone/calls/:id/mac?ticket=` (WebSocket; ticket from the `chief_call` frame, bound to the
  user's Mac device id). The room forwards carrier frames to the Mac verbatim and Mac frames to the carrier
  verbatim (`media`, `mark`, `clear`), plus one Mac-only frame, `{"event":"hangup"}`, on which the room closes the
  carrier socket (the carrier then requests `hooks/after`, which hangs up).
- The room buffers at most 2 s of carrier audio while the Mac joins; it keeps no audio after the call; it records
  `{answered, seconds}` into TeamHub's recent list.

### 3.4 Signal to the Mac

`{"type":"chief_call","callId","ticket","roomUrl","fromMasked","startedAt"}` on the signaling socket, only to a Mac
whose `register` listed capability `chief-phone-v1`. A Mac without it counts as offline for calls.

Voicemail for a Mac that was offline: on its next `hello`, TeamHub sends `{"type":"chief_voicemail","waiting":N}`;
the Mac lists, downloads, transcribes and posts each one into the Chief conversation ("Voicemail from your phone,
0:42: …", `via: "voicemail"`, the audio attached), then deletes it from the server.

## 4. The Mac bridge (hostd `chief_phone`)

- One call at a time (a second gets the busy line and goes to voicemail).
- **Speech in:** 20 ms μ-law frames → PCM16 → energy VAD with hangover (speech starts at 3 frames over the noise
  floor, ends after 600 ms quiet) → a segment → the user's transcription provider (cmux-voice catalog; the default
  on a Mac with none set is a local OpenAI-style transcription server, which the demo runs with whisper.cpp).
- **Chief:** the settled line goes to the local Chief conversation (`conversation-op message.send`, `via: "call"`);
  the bridge subscribes and takes the Chief's reply turn. While the Chief works it speaks fixed phrases by kind
  ("One moment.", "Chief is looking that up."), at most one every 6 s.
- **Speech out:** the reply as plain words (cmux-message-preview), split into sentences, each synthesized on the Mac
  (`/usr/bin/say`, 8 kHz 16-bit) → μ-law → 20 ms `media` frames paced in real time, a `mark` after each sentence.
- **Barge-in:** caller speech for 200 ms while the bridge speaks → `clear` (the carrier drops queued audio), the rest
  of the reply is dropped, the new line goes to the Chief.
- **Hang-up:** carrier `stop` or a closed room ends the call; the bridge stops its turn. The caller saying "bye",
  "goodbye", "hang up" (a settled line that is only that), the idle limit (2 min with nobody speaking and no turn at
  work) or the maximum (30 min) make the bridge say "Bye." and send `hangup`.
- **Realtime engine (optional):** with the user's own OpenAI key set for Chief calls, the bridge can instead run
  OpenAI Realtime with `g711_ulaw` in and out (no transcoding) and the Chief as its one tool, as the iPhone's live
  call does. Off by default; never on a cmux key.
- **Latency budget** (measured in the report): end of caller speech → first reply audio = VAD hangover 600 ms + STT
  + Chief first sentence + TTS first sentence + 2 relay hops. Fixed phrases cover a Chief turn longer than 1.5 s.

## 5. Settings (Mac and iPhone, same states and words)

Title "Phone Number" in the Chief section. States: not configured (carrier not set up); off (Get a Number); provisioning;
active with the number (copy, call), owner not verified (enter your number → code → "call this number from your
phone and type the code"), verified owner (masked), paused toggle, Mac status ("This Mac answers calls" / "Mac
offline: calls go to voicemail"), voicemail waiting count, Recent calls, Release Number (confirm). A privacy line:
"Calls reach only this Mac. cmux doesn't record or keep calls; voicemails are kept until your Mac gets them."

## 6. Privacy and abuse

- Caller verification by caller ID + the app-shown code; only the owner's number connects. Unknown callers hear one
  fixed line that names nobody.
- No call audio is stored in the cloud except voicemail for an offline Mac, deleted once the Mac takes it (and after
  7 days regardless). Numbers are stored E.164; the apps only ever get the owner's number masked.
- Risky Chief actions from a call wait for an in-app tap (section 1).
- Limits: 1 live call per user; 3 number provisions a day; 5 refused-caller lines a day per caller; 20 voicemails
  waiting at most (the oldest go).

## 7. Turning on a real number

Not done here: it needs a carrier account and a number, which the maintainers approve (costs and the approval
request are in the private task report). Then: the Worker secrets for the carrier, `CHIEF_PHONE_PROVIDER` set to it,
and each provisioned number's voice webhook at `/v1/chief-phone/hooks/voice` (provisioning sets it). No code changes.
