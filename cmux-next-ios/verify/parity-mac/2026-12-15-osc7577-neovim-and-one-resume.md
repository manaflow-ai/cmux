# Program resume (OSC 7577): Neovim reports its session, one resume per agent, stale pids rejected

- Section: Terminal
- Mac sends: nothing new; the Mac's daemon keeps each pane's OSC 7577 record and resumes the program in the same tab after a crash or restart (`docs/program-resume.md`)
- Phone: the restored tab and the resumed program are the Mac's own terminal, so the phone shows them like any other terminal; there is no phone-only step
- State: partial
- Notes: the resume runs in the Mac's daemon and has no UI of its own on either side (records: socket `program-resume-records`). Not checked on a phone in this PR; a phone check opens the restored tab after a Mac restart and sees Neovim or Claude running in it.
