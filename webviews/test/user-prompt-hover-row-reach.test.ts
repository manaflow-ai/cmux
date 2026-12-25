// cmux-web-test-timeout: 400
// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// Two of the person's own messages in a row, then a reply (Lawrence, 2026-12-04, a 7 s clip: "there's
// a bug here, edge case, maybe if i send two messages?"). Pointing at the upper message showed its
// action row (age, Copy, Fork, Bookmark) in the gap under it, but moving the pointer down onto that
// row hid it, so the click meant for its Copy landed in the gap (a word selection in the bubble),
// while the lower message's row stayed up with its check.
//
// The real pane on a stand-in acpmux daemon, a real mouse in WebKit (the app's engine; its hover state
// updates with the frame, and a Chromium run only repeated the same reads): for every message
// of the run, the pointer comes from the bubble's middle down onto each of its row's buttons in
// small steps, as a hand moves it. At every step the row stays shown and its button is the element
// under the pointer; a click on Copy checks that message's Copy alone, and the check goes back.
import { expect, test } from "bun:test";
import { webkit, type BrowserType, type Page } from "playwright";
import { papercutPane, type PapercutStep } from "./support/papercutChat";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";

type Probe = { shown: boolean; under: boolean; stack: string[] };

await requireBrowserLane("user-prompt-hover-row-reach.test.ts", async () => {
  const FILE = "user-prompt-hover-row-reach.test.ts";
  const update = (text: string) => ({
    method: "session/update",
    params: { sessionId: "agent-1", update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } } },
  });

  /// Messages `texts` one after another, nothing drawn between them, then the reply to the last.
  function run(texts: readonly string[], steer: boolean): PapercutStep[] {
    const steps: PapercutStep[] = [];
    texts.forEach((text, index) => {
      if (index === 0 || !steer) {
        steps.push(["mux", "user_message", { text, promptId: `p-${index}` }]);
        steps.push(["mux", "turn_started", {}]);
        // A quiet turn (it ended and wrote nothing): the next message sits right under this one, its
        // turn's empty footer between them.
        if (index < texts.length - 1) steps.push(["mux", "turn_result", { status: "completed" }]);
      } else steps.push(["mux", "user_message", { text, steer: true, promptId: `p-${index}` }]);
    });
    steps.push(["in", "agent_message_chunk", update("Answer: both panes read the same workspace.")]);
    steps.push(["mux", "turn_result", { status: "completed" }]);
    return steps;
  }

  /// At the pointer's place: the row of message `index` shown (its computed opacity) and the element
  /// under the pointer inside it, with the stack of what is there for a failure's message.
  async function probe(page: Page, index: number, x: number, y: number): Promise<Probe> {
    return page.evaluate(
      ([index, x, y]) => {
        const user = document.querySelectorAll<HTMLElement>(".cv-user")[index]!;
        const row = user.querySelector<HTMLElement>(".cv-user__actions")!;
        const hit = document.elementFromPoint(x, y);
        return {
          shown: Number(getComputedStyle(row).opacity) > 0.99,
          under: Boolean(hit && row.contains(hit)),
          stack: document
            .elementsFromPoint(x, y)
            .slice(0, 6)
            .map((el) => `${el.tagName.toLowerCase()}.${String(el.className).split(" ").slice(0, 3).join(".")}`),
        };
      },
      [index, x, y] as const,
    );
  }

  const engines: [string, BrowserType][] = [];
  for (const engine of [["webkit", webkit]] as [string, BrowserType][])
    if (await probeEngineOrSkip(FILE, engine[0], engine[1])) engines.push(engine);

  const cases: { name: string; texts: string[]; steer: boolean }[] = [
    {
      name: "two prompts",
      texts: ["do u see all the stuff on the left", "on the right, in this workspace"],
      steer: false,
    },
    {
      name: "three prompts",
      // A wide first bubble: the pointer leaves it far left of the action row.
      texts: [
        "check the left pane, the sidebar under it and every tab in the column beside the terminal, then say what each one shows",
        "and the right one",
        "then the one under it",
      ],
      steer: false,
    },
    {
      name: "prompt and two steers",
      texts: ["Fix the session list ordering", "newest first", "and keep pinned ones on top"],
      steer: true,
    },
  ];

  for (const [name, engine] of engines)
    for (const { name: shape, texts, steer } of cases)
      test(`${name}, ${shape}: the pointer reaches every button of each message's row`, async () => {
        const browser = await engine.launch({ headless: true });
        const pane = await papercutPane(() => browser, {
          turns: 1,
          running: false,
          extra: run(texts, steer),
          ready: "text=Answer: both panes",
        });
        try {
          // The clipboard keeps what a copy wrote, to read which message went.
          const page = await pane.open({ width: 1100, height: 900 }, async (page) => {
            await page.addInitScript(() => {
              const clipboard = {
                async write(items: ClipboardItem[]) {
                  const text = await (await items[0]!.getType("text/plain")).text();
                  (window as unknown as { __copied: string[] }).__copied.push(text);
                },
                async writeText(text: string) {
                  (window as unknown as { __copied: string[] }).__copied.push(text);
                },
              };
              (window as unknown as { __copied: string[] }).__copied = [];
              Object.defineProperty(navigator, "clipboard", { value: clipboard, configurable: true });
            });
          });
          const users = page.locator(".cv-user");
          const total = await users.count();
          // The seeded first turn's prompt, then the run.
          expect(total).toBe(texts.length + 1);
          const failures: string[] = [];
          for (let index = 1; index < total; index++) {
            const user = users.nth(index);
            const buttons = user.locator(".cv-user__actions .cv-iconbtn:not([aria-disabled='true'])");
            const count = await buttons.count();
            expect(count).toBeGreaterThan(0);
            // From the bubble's right end and from its left end (a wide bubble's is far left of the row).
            for (const [at, side] of [...Array(count).keys()].flatMap(
              (at) =>
                [
                  [at, "right"],
                  [at, "left"],
                ] as const,
            )) {
              await page.mouse.move(2, 2);
              const bubble = (await user.locator(".cv-user__bubble").boundingBox())!;
              const from = {
                x: side === "right" ? bubble.x + bubble.width - 20 : bubble.x + 20,
                y: bubble.y + bubble.height / 2,
              };
              await page.mouse.move(from.x, from.y);
              const box = (await buttons.nth(at).boundingBox())!;
              const to = { x: box.x + box.width / 2, y: box.y + box.height / 2 };
              // A hand's path down: one move per 3 px.
              const steps = Math.max(4, Math.ceil(Math.hypot(to.x - from.x, to.y - from.y) / 3));
              for (let step = 1; step <= steps; step++) {
                const x = from.x + ((to.x - from.x) * step) / steps;
                const y = from.y + ((to.y - from.y) * step) / steps;
                await page.mouse.move(x, y);
                // From the bubble's lower edge on: the pointer is over the row's band, which keeps it.
                if (y < bubble.y + bubble.height - 1) continue;
                // The hover state as the next frame draws it (WebKit updates it with the frame).
                await page.evaluate(() => new Promise((done) => requestAnimationFrame(() => done(null))));
                const seen = await probe(page, index, x, y);
                // Over the button's box, the button is what the pointer is on.
                const onButton = x >= box.x && x <= box.x + box.width && y >= box.y && y <= box.y + box.height;
                if (!seen.shown || (onButton && !seen.under)) {
                  failures.push(
                    `message ${index} button ${at} from the ${side} at (${x.toFixed(1)}, ${y.toFixed(1)}): shown ${seen.shown}, under ${seen.under}; ${seen.stack.join(" > ")}`,
                  );
                  break;
                }
              }
            }
          }
          console.log("HOVER_ROW_REACH", JSON.stringify({ engine: name, shape, failures }));
          expect(failures).toEqual([]);

          // As in the clip: Copy on the lower message, then the pointer goes up to the upper one.
          // The lower row goes with the pointer (a mouse click leaves no keyboard focus to keep it),
          // and the upper row's Copy copies the upper message and checks its own button.
          const clickCopy = async (index: number) => {
            const user = users.nth(index);
            await page.mouse.move(2, 2);
            const bubble = (await user.locator(".cv-user__bubble").boundingBox())!;
            await page.mouse.move(bubble.x + bubble.width - 20, bubble.y + bubble.height / 2);
            const copy = user.locator(".cv-user__actions .cv-iconbtn").first();
            const box = (await copy.boundingBox())!;
            await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2, { steps: 12 });
            await page.mouse.down();
            await page.mouse.up();
            await user.locator(".cv-user__actions [data-copied]").waitFor({ timeout: 3000 });
          };
          const shown = () =>
            page.evaluate(() =>
              [...document.querySelectorAll(".cv-user__actions")].map(
                (row) => Number(getComputedStyle(row).opacity) > 0.99,
              ),
            );
          const last = total - 1;
          await clickCopy(last);
          const upperBubble = (await users.nth(1).locator(".cv-user__bubble").boundingBox())!;
          await page.mouse.move(upperBubble.x + upperBubble.width - 20, upperBubble.y + upperBubble.height / 2, {
            steps: 12,
          });
          expect(await shown()).toEqual(Array.from({ length: total }, (_, index) => index === 1));
          await clickCopy(1);
          expect(await page.evaluate(() => (window as unknown as { __copied: string[] }).__copied)).toEqual([
            texts.at(-1)!,
            texts[0]!,
          ]);
        } finally {
          await pane.close();
          await browser.close();
        }
      }, 200_000);
});
