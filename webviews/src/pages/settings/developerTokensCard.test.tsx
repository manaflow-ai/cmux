// Settings > Developer > API Tokens always ends: a list, an empty state, or an error with Retry, never
// "Checking your tokens…" for good (Leo's NIGHTLY sat on it: a read that gave no state put the card
// back to Checking, and nothing bounded a read the host never answered).
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import { installDom } from "./testDom";
import { actTurn, until } from "../../../test/support/until";

const restore = installDom();
afterAll(() => restore());
const { renderCard, settle } = await import("./testing");
const { DeveloperTokensCard } = await import("./components/DeveloperTokensCard");
const { tokensReadBound } = await import("./components/developerTokensRead");

type Page = Awaited<ReturnType<typeof renderCard>>;
const checking = (page: Page) => page.container.querySelector("[data-tokens-checking]");
const problem = (page: Page) => page.container.querySelector("[data-tokens-problem]");
const retry = (page: Page) => page.container.querySelector<HTMLButtonElement>("[data-tokens-retry]");

test("a list whose state read fails ends in an error with Retry, and Retry lists the tokens", async () => {
  const failing: Record<string, string> = { "cmux.settings.tokens.state": "cmux.page.unavailable" };
  const page = await renderCard(<DeveloperTokensCard />, { mock: { failing } });
  await settle();
  expect(checking(page)).toBeNull();
  expect(problem(page)).not.toBeNull();
  expect(retry(page)).not.toBeNull();

  delete failing["cmux.settings.tokens.state"];
  await act(async () => retry(page)!.click());
  await settle();
  expect(checking(page)).toBeNull();
  expect(problem(page)).toBeNull();
  expect(page.container.querySelector('[data-tokens-group="me"]')).not.toBeNull();
  page.unmount();
});

test("a read the host never answers ends after the bound in an error with Retry; a late answer lists", async () => {
  const bound = tokensReadBound.ms;
  tokensReadBound.ms = 30;
  let release: () => void = () => {};
  try {
    const page = await renderCard(<DeveloperTokensCard />, {
      setup: (provider) => {
        provider.holdTokens = new Promise((resolve) => (release = resolve));
      },
    });
    expect(checking(page)).not.toBeNull();
    // The bound (30 ms) runs out with no answer.
    await until(() => checking(page) === null, actTurn);
    expect(checking(page)).toBeNull();
    expect(problem(page)?.getAttribute("data-tokens-problem")).toBe("tokens.read.timeout");
    expect(retry(page)).not.toBeNull();

    // The host answers after all: its list replaces the error.
    release();
    await settle();
    expect(problem(page)).toBeNull();
    expect(page.container.querySelector('[data-tokens-group="me"]')).not.toBeNull();
    page.unmount();
  } finally {
    tokensReadBound.ms = bound;
    release();
  }
});

test("a rejected list read ends in an error with Retry", async () => {
  const page = await renderCard(<DeveloperTokensCard />, {
    mock: {
      failing: {
        "cmux.settings.tokens.run": "cmux.page.unavailable",
        "cmux.settings.tokens.state": "cmux.page.unavailable",
      },
    },
  });
  await settle();
  expect(checking(page)).toBeNull();
  expect(problem(page)).not.toBeNull();
  expect(retry(page)).not.toBeNull();
  page.unmount();
});

test("a failed read reads again by itself while the card is shown, with no click", async () => {
  const again = tokensReadBound.againMs;
  tokensReadBound.againMs = 20;
  try {
    const failing: Record<string, string> = { "cmux.settings.tokens.state": "cmux.page.unavailable" };
    const page = await renderCard(<DeveloperTokensCard />, { mock: { failing } });
    await settle();
    expect(problem(page)).not.toBeNull();
    delete failing["cmux.settings.tokens.state"];
    // The card reads again by itself (againMs) and the read now answers.
    await until(() => problem(page) === null, actTurn);
    await settle();
    expect(problem(page)).toBeNull();
    expect(page.container.querySelector('[data-tokens-group="me"]')).not.toBeNull();
    page.unmount();
  } finally {
    tokensReadBound.againMs = again;
  }
});
