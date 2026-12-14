# Web video in a chat plays in place (PR clips, GitHub attachments)

- Section: Agent chat
- Mac sends: `media.load {src, auto: true}` for a clip on raw.githubusercontent.com or a GitHub user attachment; the Mac fetches it under its network rules and plays its copy with the first frame as a poster. Any other site waits for Load video.
- Phone: —
- State: missing
- Notes: The phone's chat shows a video link as a link. It should play the same clip-free sources inline with AVPlayer, after the same host rules (no cookies, GitHub hosts only, 32 MB without a tap). Follow-up.
