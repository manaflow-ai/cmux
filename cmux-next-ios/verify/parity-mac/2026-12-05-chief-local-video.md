# A video an agent sends from the Mac shows inline in the Chief pane (a recording, a path, a `file://` link: its first frame and length, plays on a click, no Load click)

- Section: Chief
- Mac sends: none: the Mac's native Chief transcript reads the file where it is (MessagesLabHome `HomeWebVideos`, rule CmuxEgress `WebMedia.localVideo`, schemas/web-media/policy.json `local`)
- Phone: —
- State: missing
- Notes: the phone cannot read a path on the Mac. Its read-only `file` previews (SECURITY.md) serve only the chat roots and the workspace folders; a recording on the Desktop or in /tmp is outside them, so showing it needs a trust decision for Leo first.
