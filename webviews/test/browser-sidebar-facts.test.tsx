// l10n-allow-file: test fixture chat titles, hosts and folders, not shipped UI.
// The browser sidebar cuts a chat's title with an ellipsis and does not show its machine or folder.
// They show on the row's hover card, not in a `title` tooltip: a tooltip is one line and names only a
// control that shows no text (Chief, 2026-11-21, after the tooltip cuts: "Information sighted users
// lost must still show somewhere visible").
import { afterEach, expect, test } from "bun:test";
import { BrowserSidebar } from "../src/agent-session/acpmux/browser/BrowserSidebar";
import type { BrowserWorkspaces } from "../src/agent-session/acpmux/browser/workspaces";
import type { AcpmuxSessionEntry } from "../src/agent-session/acpmux/sessionList";
import { factsCardText, renderInDom } from "./support/factsCard";

const session: AcpmuxSessionEntry = {
  sessionId: "s-1",
  title: "Fix the retry banner in the payments service",
  harness: "claude",
  peer: "cmux-lawrence-2",
  cwd: "/Users/you/fun/cmux-worktrees/payments-service/apps/checkout",
};
const workspaces: BrowserWorkspaces = {
  available: true,
  registryId: "r-1",
  workspaces: [
    {
      id: "w-1",
      name: "payments",
      title: "Payments service checkout rewrite",
      chats: [
        { tabId: "t-1", local: false, title: "Review the checkout flow", host: "cmux-lawrence-3", harness: "codex" },
      ],
    },
  ],
};
let close: (() => Promise<void>) | undefined;

afterEach(async () => {
  await close?.();
  close = undefined;
});

async function sidebar(): Promise<HTMLElement> {
  const page = await renderInDom(<BrowserSidebar sessions={[session]} workspaces={workspaces} onSelect={() => {}} />);
  close = page.close;
  return page.container;
}

test("a session row shows its whole title, machine and folder on its hover card, with no title tooltip", async () => {
  const container = await sidebar();
  const row = container.querySelector<HTMLElement>('button[data-chat="s-1"]')!;
  expect(row.hasAttribute("title")).toBe(false);
  expect(await factsCardText(row)).toBe(`${session.title}${session.peer}${session.cwd}`);
});

test("another machine's chat shows its whole title and its machine on its hover card", async () => {
  const container = await sidebar();
  const chat = container.querySelector<HTMLButtonElement>('button[data-tab="t-1"]')!;
  expect(chat.hasAttribute("title")).toBe(false);
  // It cannot open here, but it still takes hover and focus: a disabled button gets neither.
  expect(chat.disabled).toBe(false);
  expect(chat.getAttribute("aria-disabled")).toBe("true");
  expect(await factsCardText(chat)).toBe("Review the checkout flowcmux-lawrence-3");
});

test("a workspace heading shows its whole title and its name on its hover card, with no title tooltip", async () => {
  const container = await sidebar();
  const summary = container.querySelector<HTMLElement>("details[data-workspace='w-1'] > summary")!;
  expect(summary.textContent).toBe("Payments service checkout rewrite");
  expect(summary.hasAttribute("title")).toBe(false);
  expect(await factsCardText(summary)).toBe("Payments service checkout rewritepayments");
});

test("typing in the search shows the field at once and the matching rows after the transition", async () => {
  const container = await sidebar();
  const input = container.querySelector<HTMLInputElement>('input[type="search"]')!;
  const { act } = await import("react");
  const setValue = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(input), "value")!.set!;
  await act(async () => {
    setValue.call(input, "nothing like this");
    input.dispatchEvent(new input.ownerDocument.defaultView!.Event("input", { bubbles: true }));
  });
  expect(input.value).toBe("nothing like this");
  expect(container.querySelector('button[data-chat="s-1"]')).toBeNull();
  expect(container.textContent).toContain("No matching chats");
  await act(async () => {
    setValue.call(input, "retry banner");
    input.dispatchEvent(new input.ownerDocument.defaultView!.Event("input", { bubbles: true }));
  });
  expect(container.querySelector('button[data-chat="s-1"]')).not.toBeNull();
});

test("filtering preserves pinned and activity order, filters by cwd/peer/title, and keeps hover cards working after clear", async () => {
  const orderedSessions: AcpmuxSessionEntry[] = [
    {
      sessionId: "s-old",
      title: "Payments older task",
      harness: "claude",
      peer: "host-alpha",
      cwd: "/Users/you/work/billing",
      activityAt: 100,
    },
    {
      sessionId: "s-pinned",
      title: "Payments pinned task",
      harness: "codex",
      peer: "host-beta",
      cwd: "/Users/you/work/core",
      pinned: true,
      activityAt: 50,
    },
    {
      sessionId: "s-new",
      title: "Payments newest task",
      harness: "claude",
      peer: "host-gamma",
      cwd: "/Users/you/work/checkout",
      activityAt: 200,
    },
    {
      sessionId: "s-linked",
      title: "Linked workspace chat",
      harness: "claude",
      peer: "host-delta",
      cwd: "/Users/you/work/linked",
      activityAt: 300,
    },
  ];
  const ws: BrowserWorkspaces = {
    available: true,
    registryId: "r-2",
    workspaces: [
      {
        id: "w-linked",
        name: "alpha",
        title: "Alpha workspace",
        chats: [{ tabId: "t-linked", sessionId: "s-linked", local: true, title: "Old tab title", host: "This Mac" }],
      },
    ],
  };
  const picked: string[] = [];
  const page = await renderInDom(
    <BrowserSidebar sessions={orderedSessions} workspaces={ws} selected="s-new" onSelect={(id) => picked.push(id)} />,
  );
  close = page.close;
  const container = page.container;
  const flatIds = () =>
    [...container.querySelectorAll<HTMLButtonElement>("button[data-chat]:not([data-tab])")].map(
      (btn) => btn.dataset.chat,
    );

  // Linked local session is excluded from the flat list; pinned sorts first, then activity descending.
  expect(flatIds()).toEqual(["s-pinned", "s-new", "s-old"]);
  expect(container.querySelector('button[data-chat="s-new"]')?.getAttribute("aria-current")).toBe("page");

  const input = container.querySelector<HTMLInputElement>('input[type="search"]')!;
  const { act } = await import("react");
  const setValue = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(input), "value")!.set!;
  const type = async (value: string) => {
    await act(async () => {
      setValue.call(input, value);
      input.dispatchEvent(new input.ownerDocument.defaultView!.Event("input", { bubbles: true }));
    });
  };

  // Matches session title while preserving pinned -> newest -> oldest order.
  await type("PAYMENTS");
  expect(flatIds()).toEqual(["s-pinned", "s-new", "s-old"]);

  // Matches cwd and peer.
  await type("host-alpha");
  expect(flatIds()).toEqual(["s-old"]);
  await type("/work/checkout");
  expect(flatIds()).toEqual(["s-new"]);

  // Matches linked workspace by its renamed session title.
  await type("linked workspace chat");
  expect(container.querySelector("details[data-workspace='w-linked']")).not.toBeNull();
  expect(flatIds()).toEqual([]);

  // Clear restores full list, selection click works, and hover card still opens on focus.
  await type("");
  expect(flatIds()).toEqual(["s-pinned", "s-new", "s-old"]);
  const pinnedButton = container.querySelector<HTMLButtonElement>('button[data-chat="s-pinned"]')!;
  await act(async () => pinnedButton.click());
  expect(picked).toEqual(["s-pinned"]);
  expect(await factsCardText(pinnedButton)).toBe("Payments pinned taskhost-beta/Users/you/work/core");
});
