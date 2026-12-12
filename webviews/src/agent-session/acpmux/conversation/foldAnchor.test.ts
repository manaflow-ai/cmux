// Which clicks the transcript holds, and the room a collapse keeps under the rows (foldAnchor.ts), so closing a disclosure at the
// transcript's end never clamps the offset and brings the clicked line down (Leo, ask-a736047107:
// "WHEN I EXPAND THEM IT JUMPS ME DOWN AND WHEN I COLLAPSE IT JUMPS ME UP").
import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import {
  clickFold,
  FOLD_DRAW_WAIT_MS,
  FOLD_HOLD_MIN_MS,
  foldHoldTarget,
  foldHolding,
  foldRoomFor,
  foldToggleAt,
  holdFold,
  keepFold,
  lineSelector,
  notePlacement,
  opensBody,
  pushUpCut,
  toggleState,
  trimmedFoldRoom,
  verticalWheel,
} from "./foldAnchor";

describe("foldRoomFor", () => {
  test("keeps the view's end, whole pixels up", () => {
    expect(foldRoomFor(1200.4, 600)).toBe(1801);
  });
  test("never shrinks an end already kept further down", () => {
    expect(foldRoomFor(100, 600, 2000)).toBe(2000);
  });
});

describe("trimmedFoldRoom", () => {
  test("stays as it is while a fold holds its line", () => {
    expect(trimmedFoldRoom(1800, 1500, 1200, true)).toBe(1800);
  });
  test("follows the view's end up as the reader scrolls up", () => {
    expect(trimmedFoldRoom(1800, 1500, 1200, false)).toBe(1500);
  });
  test("never grows past what was kept", () => {
    expect(trimmedFoldRoom(1800, 1900, 1200, false)).toBe(1800);
  });
  test("goes once the rows reach it", () => {
    expect(trimmedFoldRoom(1800, 1800, 1800, false)).toBe(0);
    expect(trimmedFoldRoom(1800, 1500, 1600, false)).toBe(0);
  });
  test("goes once the view's own height covers it (rows shorter than the view)", () => {
    expect(trimmedFoldRoom(800, 640, 500, false, 640)).toBe(0);
  });
  test("nothing kept stays nothing", () => {
    expect(trimmedFoldRoom(0, 1500, 1200, false)).toBe(0);
  });
  // Show less under a long output, collapsed: the rows end above the view's top, so the kept room
  // would be all the reader sees. Once the hold is over it goes, and the view comes back to the rows.
  test("goes once the rows end above the view's top, so the view is never only room", () => {
    expect(trimmedFoldRoom(3000, 3000, 2200, false, 640)).toBe(0);
    // While the hold lasts the room stays (the held line is what keeps the view on the rows).
    expect(trimmedFoldRoom(3000, 3000, 2200, true, 640)).toBe(3000);
    // Rows still reaching into the view keep it: the clamp it prevents is what moved them.
    expect(trimmedFoldRoom(3000, 3000, 2500, false, 640)).toBe(3000);
  });
});

/// One transcript row holding `html`, inside a scroller.
function row(html: string) {
  const { document } = new JSDOM(
    `<div class="acpmux-scroll"><div class="acpmux-row" aria-posinset="1">${html}</div></div>`,
  ).window;
  const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
  return { document, scroller, at: (selector: string) => foldToggleAt(document.querySelector(selector), scroller) };
}

describe("foldToggleAt", () => {
  // Every control that opens or closes something in a row is held, so none of them moves the view.
  for (const [kind, html, selector] of [
    ["a tool line", '<button class="cv-tool is-toggle" aria-expanded="false"><span class="x">ls</span></button>', ".x"],
    [
      "a sent message's line (a div)",
      '<div class="cv-tool is-toggle cv-sent" role="button" aria-expanded="false"><b>to</b></div>',
      "b",
    ],
    [
      "Show more under a message",
      '<button class="cv-user__more cv-message__more" aria-expanded="false">Show more</button>',
      "button",
    ],
    [
      "Show all lines under an output",
      '<button class="cv-output-more" aria-expanded="false">Show all 80 lines</button>',
      "button",
    ],
    ["a sub-session's Raw", '<button class="cv-subsession__toggle" aria-expanded="false">Raw</button>', "button"],
    ["a file list's +N more", '<button class="acpmux-edited-more" aria-expanded="false">+3 more</button>', "button"],
    [
      "an agent message's line",
      '<div class="cv-tool cv-agentmsg__line" data-header-toggle=""><span class="cv-agentmsg__words">Asked</span></div>',
      ".cv-agentmsg__words",
    ],
    [
      "the edits card's header, at its icon",
      '<div class="acpmux-edited-head" data-header-toggle=""><span class="acpmux-edited-icon"><svg></svg></span></div>',
      ".acpmux-edited-icon",
    ],
    ["a summary", "<details><summary>Context</summary>body</details>", "summary"],
    [
      "a block's Wrap lines",
      '<button class="cv-codeblock__action" aria-pressed="false" data-fold-toggle="">wrap</button>',
      "button",
    ],
    [
      "a tool output's Raw",
      '<button class="cv-tool-output__raw" aria-pressed="false" data-fold-toggle="">Raw</button>',
      "button",
    ],
    ["a diagram's chart or code", '<button class="cv-diagram__toggle">Code</button>', "button"],
    ["a question's pill", '<button class="acpmux-question-pill" aria-expanded="false">Q</button>', "button"],
    ["a permission's details", '<button class="acpmux-ask-toggle" aria-expanded="false">Details</button>', "button"],
    ["a paste chip", '<button class="cv-user__paste" aria-expanded="false">pasted</button>', "button"],
  ] as const) {
    test(`holds ${kind}`, () => {
      expect(row(html).at(selector)).toBeDefined();
    });
  }
  // A reply's own actions change nothing in its row's height: Pin and Read aloud are `aria-pressed`
  // like Wrap lines, but a click on one while the reply streams must neither hold the row nor stop
  // following the latest reply (App.tsx's folding pass calls follow(false) for a held line).
  for (const [kind, html] of [
    [
      "a reply's Pin",
      '<button class="cv-iconbtn cv-iconbtn--compact cv-message-pin" aria-pressed="false" aria-label="Pin">p</button>',
    ],
    [
      "a reply's Read aloud",
      '<button class="cv-iconbtn cv-iconbtn--compact cv-read-aloud" aria-pressed="false" aria-label="Read aloud">r</button>',
    ],
    [
      "a reply's Read aloud while it reads (Stop)",
      '<button class="cv-iconbtn cv-iconbtn--compact cv-read-aloud" aria-pressed="true" data-reading="true">s</button>',
    ],
  ] as const) {
    test(`leaves ${kind} alone, so a click while a reply streams neither holds nor unfollows`, () => {
      const { document, scroller } = row(
        `<div class="cv-agentmsg">streaming…</div><div class="cv-turn-actions cv-reply-actions"><span class="cv-turn-action-group">${html}</span></div>`,
      );
      const button = document.querySelector<HTMLElement>(".cv-turn-action-group button")!;
      // What App.tsx's pointerdown and click handlers do with the press and the click.
      const press = foldToggleAt(button, scroller);
      const pressed = press ? holdFold(foldHoldTarget(press, scroller)) : undefined;
      const click = foldToggleAt(button, scroller);
      const anchor = click ? clickFold(foldHoldTarget(click, scroller), pressed) : undefined;
      expect(press).toBeUndefined();
      expect(anchor).toBeUndefined();
      // The next placement pass: nothing held, so it is no folding pass and follows the latest row.
      const folding = Boolean(anchor && keepFold(anchor, scroller));
      expect(folding).toBe(false);
    });
  }
  // A stacked message row's first line sits under the row and toggles it (messageLineLook.ts); it
  // goes as the row opens, so the click holds the row's line, never the first line itself.
  for (const [kind, html] of [
    [
      "a sent message",
      '<div class="cv-tool is-toggle cv-sent" role="button" aria-expanded="false"><b>to</b></div><div class="cv-msgline__preview cv-sent__below" aria-hidden><i>first</i></div>',
    ],
    [
      "an agent message",
      '<div class="cv-agentmsg"><div class="cv-tool cv-agentmsg__line" data-header-toggle=""><b>to</b></div><div class="cv-msgline__preview cv-agentmsg__below" aria-hidden><i>first</i></div></div>',
    ],
    [
      "a folded group's head",
      '<button class="cv-tool cv-message-group__head" aria-expanded="false"><b>3 messages</b></button><div class="cv-msgline__preview cv-message-group__below" aria-hidden><i>a, b</i></div>',
    ],
  ] as const) {
    test(`holds ${kind}'s line for a click on its first line`, () => {
      const { document, at } = row(html);
      const line = document.querySelector("b")!.parentElement;
      expect(at("i")).toBe(line as HTMLElement);
      expect(at(".cv-msgline__preview")).toBe(line as HTMLElement);
    });
  }
  test("leaves a menu's trigger alone", () => {
    expect(row('<button aria-expanded="false" aria-haspopup="menu">…</button>').at("button")).toBeUndefined();
  });
  test("leaves a control inside a toggle alone (a sent line's recipient, its Copy)", () => {
    const { at } = row(
      '<div class="cv-tool is-toggle cv-sent" role="button" aria-expanded="false"><button class="to">lane</button><span class="w">Sent</span></div>',
    );
    expect(at(".to")).toBeUndefined();
    expect(at(".w")).toBeDefined();
  });
  test("leaves a file link inside a tool line alone", () => {
    const { at } = row(
      '<button class="cv-tool is-toggle" aria-expanded="false"><span class="f" role="link">App.tsx</span></button>',
    );
    expect(at(".f")).toBeUndefined();
  });
  test("leaves plain text alone", () => {
    expect(row("<p>words</p>").at("p")).toBeUndefined();
  });
});

describe("foldHoldTarget", () => {
  test("a line that opens a body under itself holds itself", () => {
    const { at } = row('<button class="cv-tool is-toggle" aria-expanded="false">ls</button>');
    expect(foldHoldTarget(at("button")!).tagName).toBe("BUTTON");
  });
  test("a control under its body holds its row's top, so the body grows down and shrinks up from there", () => {
    const { at } = row('<div>text</div><button class="cv-message__more" aria-expanded="false">Show more</button>');
    expect(foldHoldTarget(at("button")!).classList.contains("acpmux-row")).toBe(true);
  });
  /// `scroller`'s view starting at viewport y 100, and the row's top at `rowTop`.
  const placed = (rowTop: number) => {
    const { at, scroller, document } = row(
      '<pre>long output</pre><button class="cv-output-more" aria-expanded="true">Show less</button>',
    );
    const rect = (top: number) => () => ({ top }) as DOMRect;
    scroller.getBoundingClientRect = rect(100);
    document.querySelector<HTMLElement>(".acpmux-row")!.getBoundingClientRect = rect(rowTop);
    return { toggle: at("button")!, scroller };
  };
  test("a row whose top is in view still holds by its top", () => {
    const { toggle, scroller } = placed(140);
    expect(foldHoldTarget(toggle, scroller).classList.contains("acpmux-row")).toBe(true);
  });
  // Show less under a long output, scrolled down to: the row's top is above the view. Held by it, the
  // collapsed row would end above the view and leave it blank (review BLOCK at 5e59e449), so the
  // control the reader clicked holds instead.
  test("a row whose top is above the view holds the clicked control", () => {
    const { toggle, scroller } = placed(-1800);
    expect(foldHoldTarget(toggle, scroller)).toBe(toggle);
  });
});

describe("foldHolding", () => {
  const toggle = { isConnected: true } as HTMLElement;
  test("holds until its time is up", () => {
    expect(foldHolding({ toggle, top: 0, until: 100 }, 50)).toBe(true);
    expect(foldHolding({ toggle, top: 0, until: 100 }, 101)).toBe(false);
  });
  test("lets go of a line that left the transcript", () => {
    expect(foldHolding({ toggle: { isConnected: false } as HTMLElement, top: 0, until: 100 }, 50)).toBe(false);
  });
  test("nothing held", () => {
    expect(foldHolding(undefined)).toBe(false);
  });
});

describe("hold timing", () => {
  const line = (top: number) =>
    ({ isConnected: true, getBoundingClientRect: () => ({ top }) }) as unknown as HTMLElement;
  test("a click keeps the place its press held, timed from the click", () => {
    const toggle = line(300);
    const pressed = { toggle, top: 200, until: 1_000 };
    const held = clickFold(toggle, pressed, 500);
    expect(held.top).toBe(200);
    expect(held.until).toBeGreaterThan(500);
  });
  test("a click on another line, or after its press let go, holds where the line is now", () => {
    const toggle = line(300);
    expect(clickFold(toggle, { toggle: line(0), top: 200, until: 1_000 }, 500).top).toBe(300);
    expect(clickFold(toggle, { toggle, top: 200, until: 400 }, 500).top).toBe(300);
  });
  test("a toggle with no fold (Reduce Motion) is still held while what it opened is placed", () => {
    expect(holdFold(line(300), 1_000).until).toBeGreaterThanOrEqual(1_000 + FOLD_HOLD_MIN_MS);
  });
  test("a hold that puts its line back does not outlast its time", () => {
    let top = 120;
    const toggle = { isConnected: true, getBoundingClientRect: () => ({ top }) } as unknown as HTMLElement;
    const scroller = { scrollTop: 0 } as HTMLElement;
    const anchor = { toggle, top: 100, until: 200 };
    expect(keepFold(anchor, scroller, 190)).toBe(true);
    expect(scroller.scrollTop).toBe(20);
    expect(anchor.until).toBe(200);
    top = 140;
    expect(keepFold(anchor, scroller, 201)).toBe(false);
  });
  test("press, click, then the row's own anchored-collapse event: the line stays where it was pressed", () => {
    const toggle = line(300);
    const clicked = clickFold(toggle, { toggle, top: 200, until: 1_000 }, 500);
    expect(clickFold(toggle, clicked, 501).top).toBe(200);
  });
  test("only a vertical wheel lets go", () => {
    expect(verticalWheel({ deltaX: 0, deltaY: 40 })).toBe(true);
    expect(verticalWheel({ deltaX: 60, deltaY: 4 })).toBe(false);
  });
});

describe("opensBody", () => {
  // Leo, 2026-11-02: "YOU EXPAND UP WHILE YOUR SCCROLL IS AT THE VERY BOTTOM ... JUST THAT CASE".
  const dom = (html: string) => {
    const { document } = new JSDOM(`<body>${html}</body>`).window;
    return document.querySelector<HTMLElement>("[data-t]")!;
  };
  test("a closed disclosure opens; an open one closes", () => {
    expect(opensBody(dom('<button data-t aria-expanded="false"></button>'))).toBe(true);
    expect(opensBody(dom('<button data-t aria-expanded="true"></button>'))).toBe(false);
  });
  test("a header toggle reads its own button, not a menu's", () => {
    expect(
      opensBody(
        dom(
          '<div data-t data-header-toggle><button aria-haspopup="menu" aria-expanded="false"></button><button aria-expanded="false"></button></div>',
        ),
      ),
    ).toBe(true);
    expect(opensBody(dom('<div data-t data-header-toggle><button aria-expanded="true"></button></div>'))).toBe(false);
  });
  test("a summary opens its closed details", () => {
    expect(opensBody(dom("<details><summary data-t>More</summary>Body</details>"))).toBe(true);
    expect(opensBody(dom("<details open><summary data-t>More</summary>Body</details>"))).toBe(false);
  });
  test("a control that says nothing of its state opens nothing", () => {
    expect(opensBody(dom("<button data-t>Raw</button>"))).toBe(false);
  });
});

describe("pushUpCut", () => {
  const inset = (frame: Keyframe) => Number(/inset\(0 0 ([\d.]+)px 0\)/.exec(String(frame.clipPath))![1]);
  test("the opened row is cut at the held line all the way, as the stack carries its foot up to it", () => {
    const frames = pushUpCut(0, 120);
    expect(frames.map((frame) => frame.offset)).toEqual([0, 1, 1]);
    expect(inset(frames[0]!)).toBe(120);
    expect(inset(frames[1]!)).toBe(0);
  });
  test("a row ending above the line is cut only until its foot rises past it", () => {
    const frames = pushUpCut(-30, 120);
    expect(inset(frames[0]!)).toBe(90);
    // Its foot is 30 px above the line once the stack has a quarter of its way left.
    expect(frames[1]!.offset).toBeCloseTo(0.75);
    expect(inset(frames[1]!)).toBe(0);
  });
  test("a row that never reaches the line, or no slide at all, is not cut", () => {
    expect(pushUpCut(-200, 120)).toEqual([]);
    expect(pushUpCut(0, 0)).toEqual([]);
  });
});

// Under load the click's change reaches the transcript later than a hold timed from the click (Leo,
// 2026-11-10, a recording at load ~260: "when things get slow this tool call expansion situatoin gets
// insanely broken"). No placement pass ran between the click and the one that placed what opened, and
// that one found the hold over: it neither put the line back nor stopped following the latest row, and
// the view jumped to the bottom with the clicked line gone from it. The hold now waits for its change
// to be drawn and placed (`notePlacement`), then runs its span.
describe("a hold under a slow render", () => {
  /// A transcript with a group's line and a command's line, each line's top read from `tops`.
  function transcript() {
    const { document } = new JSDOM(
      `<div class="acpmux-scroll"><article class="acpmux-row" data-row-id="run" aria-posinset="1">
        <button class="cv-tool is-toggle" data-tool-group="g1" aria-expanded="true">Ran 3 commands</button>
        <button class="cv-tool is-toggle" data-tool-id="c2" aria-expanded="false">Find recent commits</button>
      </article></div>`,
    ).window;
    const tops = new Map<string, number>([
      ["g1", 100],
      ["c2", 300],
    ]);
    const place = (node: HTMLElement) => {
      const id = node.getAttribute("data-tool-id") ?? node.getAttribute("data-tool-group")!;
      node.getBoundingClientRect = () => ({ top: tops.get(id) ?? 0 }) as DOMRect;
    };
    for (const node of document.querySelectorAll<HTMLElement>("button")) place(node);
    const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
    const line = () => document.querySelector<HTMLElement>('[data-tool-id="c2"]')!;
    return { document, scroller, tops, place, line };
  }

  test("no pass between the click and a render 1.2 s later: the hold is still on, then runs its span", () => {
    const { scroller, tops, line } = transcript();
    const clicked = line();
    const anchor = clickFold(clicked, undefined, 1_000, clicked);
    // A pass before the row's handler ran (a microtask after the transcript's listener): not drawn yet.
    notePlacement(anchor, false, 1_003);
    expect(anchor.pending).toBe(true);
    // The busy page draws and measures it 1.2 s later; the next pass is the first since the click.
    clicked.setAttribute("aria-expanded", "true");
    tops.set("c2", 340);
    expect(foldHolding(anchor, 2_200)).toBe(true);
    notePlacement(anchor, false, 2_200);
    expect(keepFold(anchor, scroller, 2_200)).toBe(true);
    expect(scroller.scrollTop).toBe(40);
    expect(foldHolding(anchor, 2_200 + FOLD_HOLD_MIN_MS - 1)).toBe(true);
    expect(foldHolding(anchor, 2_200 + FOLD_HOLD_MIN_MS + 1_000)).toBe(false);
  });

  test("the bug: timed from the click, the same pass found the hold over", () => {
    const { scroller, line } = transcript();
    const anchor = { toggle: line(), top: 300, until: 1_000 + FOLD_HOLD_MIN_MS };
    expect(keepFold(anchor, scroller, 2_200)).toBe(false);
  });

  test("drawn but not measured yet: the hold waits for the pass that places it", () => {
    const { scroller, line } = transcript();
    const clicked = line();
    const anchor = clickFold(clicked, undefined, 1_000, clicked);
    clicked.setAttribute("aria-expanded", "true");
    notePlacement(anchor, true, 1_500);
    expect(keepFold(anchor, scroller, 1_500)).toBe(true);
    expect(anchor.pending).toBe(true);
    notePlacement(anchor, false, 2_000);
    expect(anchor.pending).toBe(false);
    expect(anchor.until).toBe(2_000 + anchor.span!);
  });

  test("at normal speed the hold is as long as before: the change is placed in the click's own pass", () => {
    const { scroller, line } = transcript();
    const clicked = line();
    const anchor = clickFold(clicked, undefined, 1_000, clicked);
    clicked.setAttribute("aria-expanded", "true");
    notePlacement(anchor, false, 1_016);
    expect(keepFold(anchor, scroller, 1_016)).toBe(true);
    expect(anchor.until).toBe(1_016 + anchor.span!);
  });

  test("a change that never comes lets go after the wait", () => {
    const { scroller, line } = transcript();
    const anchor = clickFold(line(), undefined, 1_000, line());
    notePlacement(anchor, false, 1_010);
    expect(keepFold(anchor, scroller, 1_000 + FOLD_DRAW_WAIT_MS - 1)).toBe(true);
    expect(keepFold(anchor, scroller, 1_000 + FOLD_DRAW_WAIT_MS + 1)).toBe(false);
  });

  test("a control that says nothing of its state counts as drawn at the first placed pass", () => {
    const { document } = new JSDOM('<div class="acpmux-scroll"><button class="cv-diagram__toggle">Code</button></div>')
      .window;
    const toggle = document.querySelector<HTMLElement>("button")!;
    toggle.getBoundingClientRect = () => ({ top: 0 }) as DOMRect;
    const anchor = clickFold(toggle, undefined, 1_000, toggle);
    expect(anchor.control).toBeUndefined();
    notePlacement(anchor, false, 1_010);
    expect(foldHolding(anchor, 1_010 + anchor.span! + 1)).toBe(false);
  });

  test("a line and control a streamed update drew anew are found again", () => {
    const { document, scroller, tops, place, line } = transcript();
    const clicked = line();
    const anchor = clickFold(clicked, undefined, 1_000, clicked);
    // A new call regroups the row: React draws the line anew, open, 60 px lower.
    const again = clicked.cloneNode(true) as HTMLElement;
    again.setAttribute("aria-expanded", "true");
    place(again);
    clicked.replaceWith(again);
    tops.set("c2", 360);
    notePlacement(anchor, false, 2_500);
    expect(anchor.pending).toBe(false);
    expect(keepFold(anchor, scroller, 2_500)).toBe(true);
    expect(scroller.scrollTop).toBe(60);
    expect(anchor.toggle).toBe(again);
    expect(document.contains(anchor.toggle)).toBe(true);
  });

  test("a header redraw keeps its row-relative hold and waits for the replacement control", () => {
    const { document, scroller } = new JSDOM(
      `<div class="acpmux-scroll"><article class="acpmux-row" data-row-id="message">
        <div class="cv-agentmsg"><div class="cv-tool cv-agentmsg__line" data-header-toggle="">
          <button aria-expanded="false">Asked</button>
        </div></div>
      </article></div>`,
    ).window;
    const header = document.querySelector<HTMLElement>("[data-header-toggle]")!;
    let top = 100;
    header.getBoundingClientRect = () => ({ top }) as DOMRect;
    const anchor = clickFold(header, undefined, 1_000, header);
    const owner = header.closest(".acpmux-row")!;
    owner.innerHTML = "";
    notePlacement(anchor, false, 1_100);
    expect(anchor.pending).toBe(true);
    owner.innerHTML = `<div class="cv-agentmsg"><div class="cv-tool cv-agentmsg__line" data-header-toggle="">
      <button aria-expanded="true">Asked</button>
    </div></div>`;
    const replacement = owner.querySelector<HTMLElement>("[data-header-toggle]")!;
    replacement.getBoundingClientRect = () => ({ top: 140 }) as DOMRect;
    notePlacement(anchor, false, 1_200);
    expect(anchor.pending).toBe(false);
    expect(keepFold(anchor, scroller, 1_200)).toBe(true);
    expect(anchor.toggle).toBe(replacement);
    expect(scroller.scrollTop).toBe(40);
  });

  test("press, click, then the row's own ask after its change is drawn: the hold keeps the state from before", () => {
    const { line } = transcript();
    const clicked = line();
    const pressed = holdFold(clicked, 1_000, clicked);
    const click = clickFold(clicked, pressed, 1_050, clicked);
    clicked.setAttribute("aria-expanded", "true");
    const asked = clickFold(clicked, click, 1_051, clicked);
    expect(asked.from).toBe("false");
    notePlacement(asked, false, 1_060);
    expect(asked.pending).toBe(false);
  });

  test("a line that is gone for good lets go", () => {
    const { scroller, line } = transcript();
    const clicked = line();
    const anchor = clickFold(clicked, undefined, 1_000, clicked);
    clicked.remove();
    expect(keepFold(anchor, scroller, 1_100)).toBe(false);
  });

  // Every kind of collapsible in the chat says its state, so each one's hold waits for its render.
  for (const [kind, html] of [
    ["a tool or command line", '<button class="cv-tool is-toggle" aria-expanded="false">ls</button>'],
    ["a group's line (Ran 3 commands)", '<button data-tool-group="g" aria-expanded="false">Ran 3</button>'],
    ["a run's line", '<button data-tool-run="r" aria-expanded="false">Worked</button>'],
    ["a subagent group", '<button class="cv-subagents" aria-expanded="false">2 agents</button>'],
    ["a folded thought", '<div role="button" class="cv-thought" aria-expanded="false">Thought</div>'],
    ["an agent message's header", '<div data-header-toggle=""><button aria-expanded="false">Asked</button></div>'],
    ["a summary", "<details><summary>Context</summary>body</details>"],
    ["Raw", '<button aria-pressed="false" data-fold-toggle="">Raw</button>'],
  ] as const) {
    test(`${kind} says its state`, () => {
      const { document } = new JSDOM(html).window;
      const control = document.body.querySelector<HTMLElement>("summary, [data-header-toggle], button, [role]")!;
      expect(toggleState(control)).toBe("false");
    });
  }

  test("id-keyed lines and rows can be found again; other controls cannot", () => {
    const { document } = new JSDOM(
      '<article class="acpmux-row" data-row-id="r&quot;1"></article><button data-tool-id="t1"></button><button></button>',
    ).window;
    const [row, call, plain] = [...document.body.children] as HTMLElement[];
    expect(document.querySelector(lineSelector(row!)!)).toBe(row);
    expect(document.querySelector(lineSelector(call!)!)).toBe(call);
    expect(lineSelector(plain!)).toBeUndefined();
  });

  test("a group's line a regroup draws as a run's line is found again by its key", () => {
    const { document } = new JSDOM('<div><button data-tool-group="k1"></button></div>').window;
    const group = document.querySelector<HTMLElement>("button")!;
    const find = lineSelector(group)!;
    // A fourth call turns the group into a run: React draws the same key as `data-tool-run`.
    document.querySelector("div")!.innerHTML = '<button data-tool-run="k1"></button>';
    expect(document.querySelector(find)).toBe(document.querySelector("[data-tool-run]"));
  });
});
