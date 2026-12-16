# Settings > Chief > Phone Number (call your Chief on the phone)

- Section: Settings > Chief
- Mac sends: nothing over the link; both apps read and change the account's state through the mobile API (`GET`/`PUT /v1/me/chief-phone`, `POST`/`DELETE .../number`, `POST`/`DELETE .../owner`, `GET .../voicemails`)
- Phone: Settings > Chief > Phone Number (search "phone", "call", "number"): the number with Copy and Call, owner verification (number, then the 6-digit code to type during a call from that phone), the masked verified owner, Pause Calls, the Mac's status line, voicemails waiting, Recent Calls, Release Number with a confirmation, and the privacy line
- State: partial
- Notes: plans/cmux-next/chief-phone-call-DESIGN.md sections 3.1 and 5. Every state captured on a fleet simulator by `UITests/ChiefPhoneCaptureUITests.swift` over the DEBUG rig (`CMUX_MOBILE_CHIEF_PHONE_DEMO`). Partial: the phone lists voicemails as a count; playing one is the Mac's (it takes them into the Chief conversation). In Release builds the Chief row shows once the service has a carrier set up or the account has a number. The phone says "Your Mac" where the Mac's card says "This Mac".
