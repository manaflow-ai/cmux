# A video an agent sends from the Mac shows inline in the Chief pane (a recording, a path, a `file://` link: its first frame and length, plays on a click, no Load click)

- Section: Chief
- Mac sends: the recording's bytes over the paired link's read-only `file-preview` service, which serves an approved phone what the Mac app can read (SECURITY.md, T45; off when the person turns Let iPhones Browse Folders off)
- Phone: CmuxMobileChief `ChiefLocalVideo` and `ChiefWire.message(movies:)`: a recording on a line of its own shows as a file bubble with its first frame, a Play mark and its length; Quick Look plays it on a tap. In the Mac's Chief and every Home conversation. What loads with no tap follows the Mac pane's rule (CmuxEgress `WebMedia`): a movie by name in /tmp or a home folder, no credentials folder or secret's name, at most 32 MiB, movie bytes.
- State: done
- Notes: a path inside a sentence, `~/…` (the phone does not know the Mac's home), a larger file and a file whose bytes are not a movie stay links. The Mac pane plays in place; the phone opens Quick Look on a tap (the HIG's media preview), not an inline player.
