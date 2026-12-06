# Offer to turn on resume when an agent CLI without hooks starts (Turn On, Never for one agent, Not now)

- Section: Agents
- Mac sends: daemon subscribe event `agent-resume-offer {surface, terminal_id, agent, name}`; Turn On runs `cmux agent hook install <id>` on the Mac
- Phone: no offer; the hooks are files in the Mac's home, and the Mac shows the offer when the CLI starts
- State: not from a phone
- Notes: the offer is about hook files in the Mac's home; changing an agent's own config files on the Mac from the phone is a new trust class, so the phone gets no offer. The choices are the settings `sessions.askAgentResume` and `sessions.agentResumeNeverAsk`.
