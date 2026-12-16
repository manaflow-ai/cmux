# Official agent icons: Claude Code and Codex draw their own app marks (Claude Code's pixel mascot, the Codex mark) instead of the Claude spark and the OpenAI logo (`appearance.officialAgentIcons`, off by default on the Mac; Austin 2026-12-15)

- Section: Settings
- Mac sends: nothing; a local look (`AgentBrandCatalog.officialMarks` in the shared Swift catalog, `data-agent-icons` on every cmux page)
- Phone: always on: the app turns `AgentBrandCatalog.officialMarks` on at launch (`OfficialAgentMarks.enable()`, CmuxMobileLive), so every agent mark it draws is the official one
- State: partial
- Notes: The opposite default by decision: Austin's veto of the new marks is for the Mac only, and Aziz keeps them on the iPhone (2026-12-15), so the phone has no switch. A model's maker (a Claude model's spark, OpenAI) keeps its mark on both. A phone switch would read the same catalog flag from a phone setting.
