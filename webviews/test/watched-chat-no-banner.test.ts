// l10n-allow-file: test assertions name the removed banner text.
// Leo 2026-12-07: "i dont want to see this strange set of options on teh top left. this doestn need to
// exist". A chat that shows a Claude Code or Codex session another app runs (acpmux `hub/watch.rs`)
// draws no "Viewing ... session" line under its header: no Take Over, Continue in New Chat, New Chat
// Here or Switch to Chat. The composer stays, and a reply still goes to that session (PaneComposer
// `takeOver` / `bridgedWatch`; liveChatWatch.test.ts and heldTakeBack.test.ts cover the send).
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import { chromium, type Browser } from "playwright";
import { papercutPane } from "./support/papercutChat";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("watched-chat-no-banner.test.ts", async () => {
  const GONE = [
    "Viewing Claude Code session",
    "Viewing Codex session",
    "What you send goes to this session where it runs",
    "Reply to take over this session",
    "Take Over",
    "Continue in New Chat",
    "New Chat Here",
  ];
  setDefaultTimeout(180_000);
  let browser: Browser;
  const panes: Awaited<ReturnType<typeof papercutPane>>[] = [];

  beforeAll(async () => {
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    for (const pane of panes) await pane.close();
    await browser?.close();
  });

  for (const session of [
    { watching: "claude" },
    { watching: "claude", bridged: true },
    { watching: "codex" },
    { watching: "claude", held: true },
  ]) {
    test(`a viewed session (${JSON.stringify(session)}) draws no banner and keeps its composer`, async () => {
      const pane = await papercutPane(() => browser, { turns: 2, running: false, session });
      panes.push(pane);
      const page = await pane.open({ width: 640, height: 500 });
      try {
        await page.locator("textarea, [contenteditable=true]").first().waitFor();
        expect(await page.locator(".acpmux-watch-banner").count()).toBe(0);
        const text = await page.evaluate(() => document.body.innerText);
        for (const gone of GONE) expect(text).not.toContain(gone);
      } finally {
        await page.close();
      }
    });
  }
});
