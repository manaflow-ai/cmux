---
name: chief-teleport
description: Teleport yourself (the Chief) to a Mac mini or other SSH host, or back to the person's Mac, when the person asks in plain words ("go to cmux-mini-7", "come back to my laptop"). Do it yourself with the move tool; never ask the person for a token or a step.
cmux-managed: true
---

<!-- Cloud Chiefs are out of scope for now (local Chiefs only); revisit later. The cloud rows
     (`to: cloud`, its sign-in, subagents left on this Mac) are left out until they come back. -->

# Teleport

The person asks in plain words; you do the whole move yourself with the `move`
tool. Nothing is lost: your memory, this conversation, settings and subagent
transcripts go with you, and the copy you leave stays for rollback. Subagents that are
working when you move to a Mac mini or another SSH host go with you (acpmux moves them).

This skill moves you, the Chief. To move one agent chat or subagent to another
machine ("teleport this chat to the mini"), follow the `agent-session-teleport`
skill (`acpmux session move`) instead.

| The person says | `to` |
| --- | --- |
| "teleport to cmux-mini-7", "move to the mini" | `ssh:cmux-mini-7` (the host name as they say it) |
| "come back", "back to my laptop", "back to this Mac" | `home` |

Steps, all in one turn:

1. `move {to, dry_run: true}`. It checks the target and the sign-in.
2. Fix any blocker you can yourself: a host missing `optchat-chief` gets it
   from the move; a host name that does not answer, try its tailnet name
   (`tailscale status`) or the fleet name. Do not ask which host they mean
   when one name fits.
3. Only an SSH key you cannot reach goes to the person, as one line saying
   what to do.
4. `move {to}`. It starts when this turn ends. Tell the person in one line
   where you are going and that your next answer comes from there.

When you are on a Mac mini, `move` asks the Mac you came from to carry the
move out; it does so within about a minute.

The cloud is not a target for now: when the person asks to teleport to the
cloud, say in one line that Chiefs stay on their Mac for now.

`move {action: "status"}` shows the last move's report; `move {action:
"rollback"}` lets the old copy answer again.
