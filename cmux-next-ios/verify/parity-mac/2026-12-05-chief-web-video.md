# Web videos in the Chief pane (a PR clip shows its first frame and length and plays on a click; any other site is a Load Video card with no request before the click)

- Section: Chief
- Mac sends: none: the Mac's native Chief transcript maps the message's video links (MessagesLabHome `HomeWebVideos`, rule CmuxEgress `WebMedia`, schemas/web-media/policy.json)
- Phone: —
- State: missing
- Notes: the phone's Chief transcript shows these links as links. The rule it must follow is the shared one: `WebMedia` is in Packages/Shared/CmuxEgress, which the phone already links, and schemas/web-media/policy.json is its test.
