# Settings > Accounts > Billing: the plan and this period's usage meters (Labs `labs.billingUsage`, off by default)

- Section: Settings
- Mac sends: `cmux.settings.billing.summary` (the bundled `cmux --json billing usage`, which reads `cloud.plan.get`, `cloud.usage.current` and `cloud.machine.list`); Manage Plan and Payment runs `billing.openPortal`, Choose a Plan `palette.pro.upgrade`
- Phone: missing; Settings > Plan (`MobileSettingsPlanSection`) shows the plan and Manage, not the meters
- State: missing
- Notes: a read-only meters view on the phone reads the same three Cloud ops the phone already reaches; it waits for Leo's try of the Mac first pass (the Mac card is behind a Labs switch, off by default)
