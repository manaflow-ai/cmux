// Settings > Usage, on for everyone: it reads `cmux.settings.usage.summary` (acpmux's `_acpmux/accounts/usage`
// passed through) and draws each Claude and Codex account with one row per plan window: label, a thin bar,
// the percent, when it resets. A window from 80% takes the warning tone, from 95% danger. An account with no
// windows shows the daemon's note; an older daemon shows one plain line; a failed read says so.
import { afterAll, expect, test } from "bun:test";
import { act } from "react";
import { mockUsage } from "./mockUsage";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderCard } = await import("./testing");
const { UsageCard } = await import("./components/UsageCard");

const card = (container: HTMLElement) => container.querySelector<HTMLElement>('[data-card="usage"]')!;
const reads = (log: Array<{ op: string }>) => log.filter((call) => call.op === "cmux.settings.usage.summary").length;
const settle = () => act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
const windows = (account: Element) =>
  [...account.querySelectorAll<HTMLElement>("[data-usage-window]")].map((row) => [
    row.dataset.usageWindow,
    row.querySelector("[data-usage-percent]")?.textContent,
    row.dataset.usageTone,
  ]);

test("two accounts: provider, who, plan, one row per window with percent and reset; Refresh reads again", async () => {
  const page = await renderCard(<UsageCard />);
  const element = card(page.container);
  expect(reads(page.provider.log)).toBe(1);
  const accounts = [...element.querySelectorAll<HTMLElement>("[data-usage-account]")];
  expect(accounts.map((a) => a.dataset.usageAccount)).toEqual(["claude-work", "codex-login"]);
  const claude = accounts[0]!;
  expect(claude.querySelector("[data-usage-provider]")?.textContent).toBe("Claude");
  expect(claude.querySelector("[data-usage-who]")?.textContent).toBe("sam@example.com");
  expect(claude.querySelector("[data-usage-plan]")).not.toBeNull();
  // One account per provider: no Default marker.
  expect(element.querySelector("[data-usage-default]")).toBeNull();
  expect(windows(claude)).toEqual([
    ["session", "42%", "ok"],
    ["weekly", "18%", "ok"],
    ["weekly_opus", "7%", "ok"],
  ]);
  expect(claude.querySelector("[data-usage-window=session]")?.textContent).toStartWith("5-hour");
  expect(claude.querySelector("[data-usage-window=session] [data-usage-resets]")?.textContent).toStartWith("Resets");
  expect(windows(accounts[1]!)).toEqual([
    ["session", "12%", "ok"],
    ["weekly", "64%", "ok"],
  ]);
  expect(element.querySelector("[data-usage-checked]")?.textContent).toStartWith("Checked");
  await act(async () => element.querySelector<HTMLElement>("[data-usage-refresh]")!.click());
  await settle();
  expect(reads(page.provider.log)).toBe(2);
  page.unmount();
});

test("near the limit: warning from 80%, danger from 95%", async () => {
  const page = await renderCard(<UsageCard />, {
    setup: (provider) => void (provider.usage = mockUsage().nearLimit),
  });
  const claude = card(page.container).querySelector('[data-usage-account="claude-work"]')!;
  expect(windows(claude)).toEqual([
    ["session", "96%", "over"],
    ["weekly", "83%", "near"],
    ["weekly_opus", "31%", "ok"],
  ]);
  page.unmount();
});

test("no windows: the daemon's note; two accounts of one provider mark the default", async () => {
  const page = await renderCard(<UsageCard />, {
    setup: (provider) => void (provider.usage = mockUsage().claudeNoData),
  });
  const element = card(page.container);
  const work = element.querySelector<HTMLElement>('[data-usage-account="claude-work"]')!;
  expect(work.dataset.usageState).toBe("noData");
  expect(work.querySelector("[data-usage-note]")?.textContent).toContain("during a chat");
  expect(work.querySelector("[data-usage-default]")?.textContent).toBe("Default");
  expect(element.querySelector('[data-usage-account="claude-side"] [data-usage-default]')).toBeNull();
  page.unmount();
});

test("a skipped account shows its note and no bars", async () => {
  const page = await renderCard(<UsageCard />, {
    setup: (provider) => void (provider.usage = mockUsage().skippedKeychain),
  });
  const codex = card(page.container).querySelector<HTMLElement>('[data-usage-account="codex-login"]')!;
  expect(codex.dataset.usageState).toBe("skipped");
  expect(codex.querySelector('[role="meter"]')).toBeNull();
  expect(codex.querySelector("[data-usage-note]")?.textContent).toContain("keychain");
  page.unmount();
});

test("an older daemon: one plain line, no error; no accounts: its own line", async () => {
  const older = await renderCard(<UsageCard />, {
    setup: (provider) => void (provider.usage = mockUsage().unavailable),
  });
  const element = card(older.container);
  expect(element.querySelector<HTMLElement>("[data-usage-empty]")?.dataset.usageEmpty).toBe("unavailable");
  expect(element.querySelector('[role="alert"]')).toBeNull();
  expect(element.querySelector("[data-usage-checked]")).toBeNull();
  older.unmount();
  const none = await renderCard(<UsageCard />, { setup: (provider) => void (provider.usage = mockUsage().empty) });
  expect(card(none.container).querySelector<HTMLElement>("[data-usage-empty]")?.dataset.usageEmpty).toBe("none");
  none.unmount();
});

test("a failed read says so", async () => {
  const page = await renderCard(<UsageCard />, { setup: (provider) => void (provider.usage = null) });
  expect(card(page.container).querySelector("[data-usage-failed]")?.textContent).toBe("Could not read usage.");
  page.unmount();
});
