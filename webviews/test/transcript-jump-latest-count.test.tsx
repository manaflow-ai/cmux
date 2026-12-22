// The agent chat's Jump to latest badge (agent-session/acpmux/transcript/JumpButtons.tsx): the transcript
// passes the "new since you looked" count (useListSince's `unreadCount`, AnchoredList and
// TanStackTranscript through transcriptShell) and the button draws it as `.acpmux-jump-latest__count`
// and names it in its label. No count (undefined) or none (0) draws no badge.
import { expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { JSDOM } from "jsdom";
import { importWithDom } from "./support/importWithDom";

const { JumpToLatest } = await importWithDom(() => import("../src/agent-session/acpmux/transcript/JumpButtons"));
const { translate } = await importWithDom(() => import("../src/agent-session/acpmux/i18n"));

function draw(unreadCount: number | undefined) {
  const markup = renderToStaticMarkup(
    <JumpToLatest shown working={false} lift={0} onJump={() => undefined} unreadCount={unreadCount} />,
  );
  const { document } = new JSDOM(markup).window;
  const button = document.querySelector<HTMLButtonElement>("button.acpmux-jump-latest")!;
  return { button, badge: button.querySelector(".acpmux-jump-latest__count") };
}

test("the agent chat's Jump to latest shows the since count, and none without one", () => {
  const plain = translate("transcript.jumpLatest");

  for (const none of [undefined, 0]) {
    const { button, badge } = draw(none);
    expect(badge).toBeNull();
    expect(button.getAttribute("aria-label")).toBe(plain);
  }

  const three = draw(3);
  expect(three.badge?.textContent).toBe("3");
  expect(three.badge?.getAttribute("aria-hidden")).toBe("true");
  expect(three.button.getAttribute("aria-label")).toBe(`${plain}, ${translate("since.messages", { n: 3 })}`);

  const many = draw(1500);
  expect(many.badge?.textContent).toBe("999+");
  expect(many.button.getAttribute("aria-label")).toBe(`${plain}, ${translate("since.messages", { n: "999+" })}`);
});
