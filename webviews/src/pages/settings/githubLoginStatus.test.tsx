// Settings > Cloud > Use My GitHub Login (`cloud.useMyGitHubLogin`): the switch, and beside it the state
// `cmux carrier github-login-status` answered (RFD 0241, cmux#69162). With the flag unset the host answers null
// and the row is the plain switch it was.
import { afterAll, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { SchemaRow } from "./schema";
import type { GitHubLoginStatus } from "./ops";

const restore = installDom();
afterAll(() => restore());
const { renderCard, click, ops } = await import("./testing");
const { GitHubLoginEditor, GITHUB_LOGIN_KEY, GITHUB_LOGIN_STATE_KEYS } = await import("./editors/GitHubLoginEditor");
const { english } = await import("./strings");
const { ToggleEditor } = await import("./editors/ToggleEditor");

const row = { key: GITHUB_LOGIN_KEY, kind: "toggle", default: true } as unknown as SchemaRow;

const render = (status: GitHubLoginStatus | null, value = true) =>
  renderCard(<GitHubLoginEditor row={row} value={value} disabled={false} labelId="login" />, {
    setup: (provider) => {
      provider.gitHubLoginStatus = status;
    },
  });

test("with no answer (the flag unset) the row is the switch alone", async () => {
  const page = await render(null);
  expect(page.container.querySelector("[data-github-login-state]")).toBeNull();
  expect(page.container.querySelector("button[role='switch']")).not.toBeNull();
  // The same markup ToggleEditor draws: no wrapper, so the flag-off page is unchanged.
  const plain = await renderCard(<ToggleEditor row={row} value={true} disabled={false} labelId="login" />);
  const markup = (html: string) => html.replace(/ id="base-ui-[^"]*"/g, "");
  expect(markup(page.container.innerHTML)).toBe(markup(plain.container.innerHTML));
  plain.unmount();
  page.unmount();
});

test("each state shows its sentence, and a state to fix on this Mac its step", async () => {
  for (const state of Object.keys(GITHUB_LOGIN_STATE_KEYS) as GitHubLoginStatus["state"][]) {
    const next = state === "sso" ? "Authorize your token for the org's SSO on github.com" : undefined;
    const page = await render({ ok: true, state, machines: 1, login: "octocat", next_step: next });
    const line = page.container.querySelector<HTMLElement>(`[data-github-login-state="${state}"]`)!;
    expect(line.textContent).toContain(english(GITHUB_LOGIN_STATE_KEYS[state]));
    expect(english(GITHUB_LOGIN_STATE_KEYS[state])).not.toBe(GITHUB_LOGIN_STATE_KEYS[state]);
    expect(line.querySelector("[data-github-login-next]")?.textContent ?? null).toBe(next ?? null);
    page.unmount();
  }
});

test("flipping the switch writes the key and reads the state again", async () => {
  const page = await render({ ok: true, state: "carried", machines: 2, login: "octocat" });
  const before = ops(page.provider, "cmux.settings.cloud.githubLogin.status").length;
  page.provider.gitHubLoginStatus = { ok: true, state: "forgetting", machines: 2, login: "octocat" };
  await click(page.container.querySelector("button[role='switch']")!);
  expect(ops(page.provider, "cmux.settings.set")).toContainEqual({ key: GITHUB_LOGIN_KEY, value: false });
  expect(ops(page.provider, "cmux.settings.cloud.githubLogin.status").length).toBeGreaterThan(before);
  page.unmount();
});
