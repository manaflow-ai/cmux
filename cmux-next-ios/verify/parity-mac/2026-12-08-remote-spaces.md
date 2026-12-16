# Remote Spaces: a space runs on a chosen computer (This Mac or an SSH host), and its localhost links open through that host

- Section: Spaces
- Mac sends: none (the Mac sets the space's `default_session_id` and follows through the daemon's existing profile update)
- Phone: none
- State: exception (Mac-only for now)
- Notes: The Computer row is on the Mac's Create a Space page, and the Mac makes the SSH connection. The binding is the daemon's existing profile fields, so the phone reads the same space. Remote localhost links go through the Mac's remote-localhost forward, which the phone does not have yet. Follow-up: the phone opens a Remote Space's workspaces on that host.
