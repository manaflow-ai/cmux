# Plans and credits

What is free, what costs money, and how cmux credits work.

> Paid plans for cmux-next are in preview and not on sale yet. Prices and limits can change before launch. This page says how billing works, not what it costs.

## Free

- The app, the CLI, terminals, browser tabs, remote machines, and Home are free.
- Agents that use your own Claude Code or Codex sign-in, or your own API key, are free. cmux does not meter them or see their bill.
- Signed-in users can use Particle models free within fair-use limits after agreeing to share data. A limited zero data retention trial may also be available. Cloud machine time is billed separately.

## Model credits and Cloud machine time

Free shared-data chats and free zero data retention (ZDR) trials use no model credits. Paid Particle chats with ZDR use an eligible plan allowance or prepaid model credits. Cloud machine minutes are separate.

If your account offers prepaid packs, check the price and how many model credits or machine minutes the pack adds before you buy.

## Plans

Your plan determines how much model usage and machine time you get, how many Cloud machines you can run at once and which sizes you can choose.

## See your usage

Open Settings > Accounts > Billing to check model usage and Cloud machine time. Each row shows any extra credits or minutes you have left. To see your accounts and sign-ins, run the following command.

```bash
cmux accounts show
```

- [Agents and subagents](agents.md)
- [Cloud machines](cloud.md)
- [Run agents on your own API keys](own-keys.md)
- [Audit agent spend](agent-spend.md)
