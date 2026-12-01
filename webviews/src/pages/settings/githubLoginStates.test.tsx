// Settings > Cloud > Use my GitHub login (RFD 0241, Settings states): under the toggle, each machine's
// GitHub login state and next step as the host's machine rows carry it (`github_login`); with no
// machine carrying one (the sync is flagged off) nothing new draws.
import { act } from "react";
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderPage, rowElement, settle } = await import("./testing");
const { USE_MY_GITHUB_LOGIN_KEY } = await import("./components/GitHubLoginStatesRow");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

test("no machine with a GitHub login state draws nothing under the toggle", async () => {
  page = await renderPage({ path: "/settings/cloud" });
  rowElement(page.container, USE_MY_GITHUB_LOGIN_KEY);
  expect(page.container.querySelector("[data-github-login-states]")).toBeNull();
});

test("each machine's state and next step show under Use my GitHub login", async () => {
  page = await renderPage({ path: "/settings/cloud" });
  const host = page.provider.host;
  await act(async () =>
    page!.provider.setHost({
      ...host,
      machines: [
        ...host.machines,
        {
          id: "vm_a",
          title: "Box",
          subtitle: null,
          active: true,
          github_login: { state: "synced", label: "Synced", next_step: null },
        },
        {
          id: "vm_b",
          title: "Team box",
          subtitle: null,
          active: false,
          github_login: {
            state: "shared_machine",
            label: "Team machine",
            next_step: "Team machines use the GitHub App",
          },
        },
      ],
    }),
  );
  await settle();
  const states = page.container.querySelector<HTMLElement>("[data-github-login-states]");
  expect(states).not.toBeNull();
  expect(rowElement(page.container, USE_MY_GITHUB_LOGIN_KEY).nextElementSibling).toBe(states);
  const lines = [...states!.querySelectorAll<HTMLElement>("[data-github-login-machine]")].map(
    (line) => line.textContent,
  );
  expect(lines).toEqual(["Box: Synced", "Team box: Team machine. Team machines use the GitHub App"]);
  expect(states!.textContent).toContain("GitHub login on each machine");
});
