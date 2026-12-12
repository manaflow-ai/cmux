# Offer to turn on resume when an agent CLI without hooks starts (Turn On, Never for one agent, Not now)

- Section: Agents
- Mac sends: daemon subscribe event `agent-resume-offer {surface, terminal_id, agent, name}`; Turn On runs `cmux agent hook install <id>` on the Mac
- Phone: no offer yet; the Mac shows it when the CLI starts
- State: missing
- Notes: the offer is about hook files in the Mac's home. Since T45 (2026-12-06) no trust rule keeps it off an approved phone ([SECURITY.md](../../SECURITY.md) "An approved phone has the Mac app's rights"); a phone version shows the same `agent-resume-offer` event and has the Mac run the same install (a follow-up). The choices are the settings `sessions.askAgentResume` and `sessions.agentResumeNeverAsk`.
