# Space computer and folder: change a space's computer after it is made, its start folder on that computer, and the space dot

- Section: Spaces
- Mac sends: none new on the daemon wire (the Mac sets `default_session_id`, `follows` and `defaults.cwd` through the existing profile update; the folder picker over a remote computer reads that computer's daemon `fs.list`)
- Phone: none
- State: missing
- Notes: Mac only for now: Set Space Computer… and Set Space Folder… (space menu Options ▸, palette, `cmux space set-computer`, `cmux space set-folder`, MCP) and the attention dot on a space mark when its computer is offline or needs sign-in. The phone reads the same profile fields, so a space changed on the Mac lists the same workspaces on the phone. The phone has no Set Space Computer or Set Space Folder action and draws no attention dot yet; nothing stops it but work, so the state is missing, not a phone limit.
