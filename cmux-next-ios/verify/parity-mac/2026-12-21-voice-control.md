# Voice control: Chief's voice mode moves around the app and never speaks

- Section: Chief
- Mac sends: nothing; speech, understanding and navigation all run on the phone
- Phone: Chief › "…" › Control with Voice, the Action Button or Siri: say where to go (a tab, a workspace, one of its tabs, a setting's row, a place in a chat) and the phone goes there; what it heard and did shows on a bar at the top, silently
- State: phone only
- Notes: hidden for v1 (`features.voiceControl`, Debug and Demo builds only, as every microphone use is). It is an allowlist of open, show and scroll (`VoiceCommand`); closing, deleting, sending, stopping, approving, signing out and changing a setting are refused. A Mac counterpart would reuse `cmux-voice-command`, the shared matcher.
