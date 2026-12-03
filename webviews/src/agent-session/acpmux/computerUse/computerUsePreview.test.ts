import { describe, expect, test } from "bun:test";
import { transcriptColumn } from "../model";
import {
  closeComputerUsePreview,
  computerUsePreviewWidth,
  computerUsePreviewTitle,
  computerUsePreviewDocked,
  computerUsePreviewPlace,
  currentComputerUsePreview,
  dragFraction,
  moveComputerUsePreview,
  PERSON_POINTER_IDLE_MS,
  readComputerUsePreview,
  resizePreviewBox,
  setComputerUsePreview,
  setComputerUsePreviewControls,
  setComputerUsePreviewLingerTimer,
} from "./computerUsePreview";

/// Runs `body` with the card's moving and full size on.
const withControls = (body: () => void) => () => {
  setComputerUsePreviewControls(true);
  try {
    body();
  } finally {
    setComputerUsePreviewControls(true);
  }
};

const frame = "data:image/jpeg;base64,AA==";
const icon = "data:image/png;base64,AA==";
const column = { min: 720, max: 800 };

describe("computerUsePreview", () => {
  test("reads a running card and a done card with its icon", () => {
    expect(readComputerUsePreview({ session: "cua_1", app: "Calculator", done: false, frame })).toEqual({
      session: "cua_1",
      app: "Calculator",
      done: false,
      frame,
    });
    expect(readComputerUsePreview({ session: "cua_1", app: "Calculator", done: true, frame, icon })).toEqual({
      session: "cua_1",
      app: "Calculator",
      done: true,
      frame,
      icon,
    });
  });

  test("takes only image data URLs", () => {
    expect(
      readComputerUsePreview({ session: "cua_1", app: "Calculator", done: false, frame: "https://x.test/a.png" }),
    ).toBe(null);
    expect(
      readComputerUsePreview({ session: "cua_1", app: "Calculator", done: false, frame, icon: "javascript:alert(1)" }),
    ).toEqual({ session: "cua_1", app: "Calculator", done: false, frame });
  });

  test("a running card takes the agent's last click; a done or malformed one has none", () => {
    const pointer = { x: 0.5, y: 0.25, click: 3 };
    expect(readComputerUsePreview({ session: "cua_1", app: "", done: false, frame, pointer })?.pointer).toEqual(
      pointer,
    );
    expect(readComputerUsePreview({ session: "cua_1", app: "", done: true, frame, pointer })?.pointer).toBeUndefined();
    expect(
      readComputerUsePreview({
        session: "cua_1",
        app: "",
        done: false,
        frame,
        pointer: { ...pointer, windowWidth: 230 },
      })?.pointer?.windowWidth,
    ).toBe(230);
    expect(
      readComputerUsePreview({
        session: "cua_1",
        app: "",
        done: false,
        frame,
        pointer: { ...pointer, windowWidth: -1 },
      })?.pointer,
    ).toEqual(pointer);
    for (const bad of [{ x: 1.5, y: 0, click: 1 }, { x: 0, y: "0", click: 1 }, { x: 0, y: 0 }, null, "0,0"]) {
      expect(
        readComputerUsePreview({ session: "cua_1", app: "", done: false, frame, pointer: bad })?.pointer,
      ).toBeUndefined();
    }
  });

  test("a new click at the same frame is a change", () => {
    setComputerUsePreview({ session: "cua_1", app: "", done: false, frame, pointer: { x: 0.5, y: 0.5, click: 1 } });
    const first = currentComputerUsePreview();
    setComputerUsePreview({ session: "cua_1", app: "", done: false, frame, pointer: { x: 0.5, y: 0.5, click: 2 } });
    expect(currentComputerUsePreview()).not.toBe(first);
    expect(currentComputerUsePreview()?.pointer?.click).toBe(2);
    setComputerUsePreview(null);
  });

  test("a running card takes both telepointers; a done or malformed one has none", () => {
    const telepointers = {
      agent: { x: 0.4, y: 0.6, visible: true, ageMs: 250 },
      person: { x: 1, y: 0.5, visible: false, ageMs: 2250, idle: true },
    };
    const read = readComputerUsePreview({ session: "cua_1", app: "", done: false, frame, telepointers });
    expect(read?.telepointers).toEqual({
      agent: { x: 0.4, y: 0.6, visible: true, ageMs: 250, idle: false },
      person: { x: 1, y: 0.5, visible: false, ageMs: 2250, idle: true },
    });
    expect(
      readComputerUsePreview({ session: "cua_1", app: "", done: true, frame, telepointers })?.telepointers,
    ).toBeUndefined();
    // An age past the idle time dims it even without the host's flag; a bad age is dropped.
    expect(
      readComputerUsePreview({
        session: "cua_1",
        app: "",
        done: false,
        frame,
        telepointers: { person: { x: 0.1, y: 0.1, visible: true, ageMs: PERSON_POINTER_IDLE_MS } },
      })?.telepointers?.person?.idle,
    ).toBe(true);
    expect(
      readComputerUsePreview({
        session: "cua_1",
        app: "",
        done: false,
        frame,
        telepointers: { person: { x: 0.1, y: 0.1, visible: true, ageMs: -5 } },
      })?.telepointers,
    ).toEqual({ person: { x: 0.1, y: 0.1, visible: true, idle: false } });
    for (const bad of [{ x: 1.5, y: 0, visible: true }, { x: 0, y: 0 }, { x: 0, y: 0, visible: "yes" }, null, 3]) {
      expect(
        readComputerUsePreview({ session: "cua_1", app: "", done: false, frame, telepointers: { person: bad } })
          ?.telepointers,
      ).toBeUndefined();
    }
  });

  test("the person's pointer moving at the same frame is a change; a re-aged one is not", () => {
    const person = { x: 0.5, y: 0.5, visible: true, ageMs: 0 };
    setComputerUsePreview({ session: "cua_1", app: "", done: false, frame, telepointers: { person } });
    const first = currentComputerUsePreview();
    setComputerUsePreview({
      session: "cua_1",
      app: "",
      done: false,
      frame,
      telepointers: { person: { ...person, ageMs: 40 } },
    });
    expect(currentComputerUsePreview()).toBe(first);
    setComputerUsePreview({
      session: "cua_1",
      app: "",
      done: false,
      frame,
      telepointers: { person: { ...person, x: 0.6 } },
    });
    expect(currentComputerUsePreview()).not.toBe(first);
    expect(currentComputerUsePreview()?.telepointers?.person?.x).toBe(0.6);
    const moved = currentComputerUsePreview();
    setComputerUsePreview({
      session: "cua_1",
      app: "",
      done: false,
      frame,
      telepointers: { person: { ...person, x: 0.6, visible: false } },
    });
    expect(currentComputerUsePreview()).not.toBe(moved);
    setComputerUsePreview(null);
  });

  test("a null push or a malformed card hides it", () => {
    setComputerUsePreview({ session: "cua_1", app: "Calculator", done: false, frame });
    expect(currentComputerUsePreview()?.session).toBe("cua_1");
    setComputerUsePreview(null);
    expect(currentComputerUsePreview()).toBe(null);
    setComputerUsePreview({ session: "", frame });
    expect(currentComputerUsePreview()).toBe(null);
  });

  test(
    "a close dismisses that session's card at once, and a newer session still shows",
    withControls(() => {
      setComputerUsePreview({ session: "cua_2", app: "Calculator", done: false, frame });
      closeComputerUsePreview("cua_2");
      expect(currentComputerUsePreview()).toBe(null);
      // A host that keeps no place still sends the card: it stays dismissed until the host takes it away.
      setComputerUsePreview({ session: "cua_2", app: "Calculator", done: true, frame });
      expect(currentComputerUsePreview()).toBe(null);
      // The host echoing the hide keeps it dismissed too.
      setComputerUsePreview({ session: "cua_2", app: "Calculator", done: true, frame, hidden: true });
      expect(currentComputerUsePreview()).toBe(null);
      setComputerUsePreview({ session: "cua_3", app: "Notes", done: false, frame });
      expect(currentComputerUsePreview()?.session).toBe("cua_3");
      expect(currentComputerUsePreview()?.hidden).toBeUndefined();
      setComputerUsePreview(null);
    }),
  );

  test(
    "a card hidden here comes back when the host shows it from another surface",
    withControls(() => {
      const place = { x: 1, y: 0, size: "small" };
      setComputerUsePreview({ session: "cua_9", app: "Notes", done: false, frame, place });
      closeComputerUsePreview("cua_9");
      // The host echoes the hide: the page's move is done, the card stays dismissed.
      setComputerUsePreview({ session: "cua_9", app: "Notes", done: false, frame, place, hidden: true });
      expect(currentComputerUsePreview()).toBe(null);
      // Another surface shows it: the host's push says shown, and this page draws it.
      setComputerUsePreview({ session: "cua_9", app: "Notes", done: false, frame, place });
      expect(currentComputerUsePreview()?.session).toBe("cua_9");
      expect(currentComputerUsePreview()?.hidden).toBeUndefined();
      setComputerUsePreview(null);
    }),
  );

  test("reads the host's place and hidden flag, clamped, with small as the size it does not know", () => {
    expect(
      readComputerUsePreview({
        session: "cua_1",
        app: "",
        done: false,
        frame,
        place: { x: 2, y: -1, size: "huge" },
        hidden: true,
      }),
    ).toEqual({ session: "cua_1", app: "", done: false, frame, place: { x: 1, y: 0, size: "small" }, hidden: true });
    expect(
      readComputerUsePreview({ session: "cua_1", app: "", done: false, frame, place: { x: "left" } })?.place,
    ).toBeUndefined();
  });

  test(
    "a move shows at once and the host's push takes over once it agrees",
    withControls(() => {
      setComputerUsePreview({
        session: "cua_5",
        app: "Calculator",
        done: false,
        frame,
        place: { x: 1, y: 0, size: "small" },
      });
      moveComputerUsePreview("cua_5", { x: 0.25, y: 0.5 });
      expect(computerUsePreviewPlace(currentComputerUsePreview()!)).toEqual({ x: 0.25, y: 0.5, size: "small" });
      // A frame already on its way, with the old place: the move still shows.
      setComputerUsePreview({
        session: "cua_5",
        app: "Calculator",
        done: false,
        frame: `${frame}B`,
        place: { x: 1, y: 0, size: "small" },
      });
      expect(computerUsePreviewPlace(currentComputerUsePreview()!).x).toBe(0.25);
      // The host agrees, then moves it on (another surface): the host's place shows.
      setComputerUsePreview({
        session: "cua_5",
        app: "Calculator",
        done: false,
        frame,
        place: { x: 0.25, y: 0.5, size: "small" },
      });
      setComputerUsePreview({
        session: "cua_5",
        app: "Calculator",
        done: false,
        frame,
        place: { x: 0, y: 1, size: "large" },
      });
      expect(computerUsePreviewPlace(currentComputerUsePreview()!)).toEqual({ x: 0, y: 1, size: "large" });
      setComputerUsePreview(null);
    }),
  );

  test(
    "a host that keeps no place keeps the page's move",
    withControls(() => {
      setComputerUsePreview({ session: "cua_6", app: "Calculator", done: false, frame });
      moveComputerUsePreview("cua_6", { x: 0, size: "full" });
      setComputerUsePreview({ session: "cua_6", app: "Calculator", done: false, frame: `${frame}C` });
      expect(computerUsePreviewPlace(currentComputerUsePreview()!)).toEqual({ x: 0, y: 0, size: "full" });
      setComputerUsePreview(null);
    }),
  );

  test("only the top right, small and shown card is docked at its resting place", () => {
    const card = { session: "cua_1", app: "", done: false, frame };
    expect(computerUsePreviewDocked(card)).toBe(true);
    expect(computerUsePreviewDocked({ ...card, place: { x: 1, y: 0, size: "small" } })).toBe(true);
    expect(computerUsePreviewDocked({ ...card, place: { x: 0.5, y: 0, size: "small" } })).toBe(false);
    expect(computerUsePreviewDocked({ ...card, place: { x: 1, y: 0, size: "large" } })).toBe(false);
    expect(computerUsePreviewDocked({ ...card, hidden: true })).toBe(false);
    // With the Labs controls off the card stays at the top right at either size.
    expect(computerUsePreviewDocked({ ...card, place: { x: 1, y: 0, size: "large" } }, false)).toBe(true);
    expect(computerUsePreviewDocked({ ...card, hidden: true }, false)).toBe(false);
  });

  test("with the Labs controls off, a close takes the card away and a place is not drawn", () => {
    setComputerUsePreviewControls(false);
    try {
      setComputerUsePreview({
        session: "cua_7",
        app: "Calculator",
        done: false,
        frame,
        place: { x: 0, y: 1, size: "full" },
      });
      expect(computerUsePreviewPlace(currentComputerUsePreview()!)).toEqual({ x: 1, y: 0, size: "small" });
      moveComputerUsePreview("cua_7", { size: "large" });
      expect(computerUsePreviewPlace(currentComputerUsePreview()!)).toEqual({ x: 1, y: 0, size: "large" });
      closeComputerUsePreview("cua_7");
      expect(currentComputerUsePreview()).toBe(null);
      // The daemon keeps the closed card hidden: nothing draws.
      setComputerUsePreview({ session: "cua_7", app: "Calculator", done: false, frame, hidden: true });
      expect(currentComputerUsePreview()).toBe(null);
      setComputerUsePreview({ session: "cua_8", app: "Notes", done: false, frame, hidden: true });
      expect(currentComputerUsePreview()).toBe(null);
      setComputerUsePreview(null);
    } finally {
      setComputerUsePreviewControls(true);
    }
  });

  test("a drag moves by the pointer's share of the room and stays inside it", () => {
    expect(dragFraction(1, -150, 300)).toBe(0.5);
    expect(dragFraction(0.5, 1000, 300)).toBe(1);
    expect(dragFraction(0.5, -1000, 300)).toBe(0);
    // A pane with no room left (the card fills it): the place stays.
    expect(dragFraction(0.4, 50, 0)).toBe(0.4);
    expect(dragFraction(0.4, 50, -10)).toBe(0.4);
  });

  test("resizePreviewBox preserves aspect ratio, clamps to pane bounds, and anchors the opposite edge", () => {
    const pane = { width: 800, height: 600, top: 52, margin: 12 };
    const start = { left: 200, top: 100, width: 200, height: 100 };
    // Dragging east grows width while keeping left edge at 200.
    const east = resizePreviewBox({ edge: "e", dx: 100, dy: 0, start, pane });
    expect(east.width).toBe(300);
    expect(east.x).toBeCloseTo((200 - 12) / (800 - 300 - 24), 5);
    // Dragging west left by 80px grows width to 280 while keeping right edge pinned at 400 (left=120).
    const west = resizePreviewBox({ edge: "w", dx: -80, dy: 0, start, pane });
    expect(west.width).toBe(280);
    expect(west.x).toBeCloseTo((120 - 12) / (800 - 280 - 24), 5);
    // Dragging past minimum clamps to minWidth.
    expect(resizePreviewBox({ edge: "se", dx: -500, dy: -500, start, pane }).width).toBe(140);
    // Dragging past pane clamps inside pane width.
    expect(resizePreviewBox({ edge: "se", dx: 2000, dy: 0, start, pane }).width).toBe(776);
  });

  test(
    "manual width persists across host frame pushes and clears on width: null",
    withControls(() => {
      setComputerUsePreview({
        session: "cua_resize_1",
        app: "Chrome",
        done: false,
        frame,
        place: { x: 0.5, y: 0.5, size: "small" },
      });
      moveComputerUsePreview("cua_resize_1", { x: 0.4, y: 0.5, width: 420 });
      expect(computerUsePreviewPlace(currentComputerUsePreview()!)).toEqual({
        x: 0.4,
        y: 0.5,
        size: "small",
        width: 420,
      });
      // Host echoes x/y without width: manual width stays intact.
      setComputerUsePreview({
        session: "cua_resize_1",
        app: "Chrome",
        done: false,
        frame: `${frame}D`,
        place: { x: 0.4, y: 0.5, size: "small" },
      });
      expect(computerUsePreviewPlace(currentComputerUsePreview()!).width).toBe(420);
      expect(computerUsePreviewDocked(currentComputerUsePreview()!)).toBe(false);
      // Clearing manual width restores preset sizing.
      moveComputerUsePreview("cua_resize_1", { size: "small", width: null });
      expect(computerUsePreviewPlace(currentComputerUsePreview()!).width).toBeUndefined();
      setComputerUsePreview(null);
    }),
  );

  test(
    "closing multiple sessions keeps every closed session dismissed",
    withControls(() => {
      setComputerUsePreview({ session: "cua_x1", app: "Chrome", done: false, frame });
      closeComputerUsePreview("cua_x1");
      setComputerUsePreview({ session: "cua_x2", app: "Notes", done: false, frame });
      closeComputerUsePreview("cua_x2");
      setComputerUsePreview({ session: "cua_x1", app: "Chrome", done: false, frame: `${frame}E` });
      expect(currentComputerUsePreview()).toBe(null);
      setComputerUsePreview(null);
    }),
  );

  test("the title is the app's name, or none when the host knows none", () => {
    const card = { session: "cua_1", done: false, frame };
    expect(computerUsePreviewTitle({ ...card, app: "Calculator" })).toBe("Calculator");
    expect(computerUsePreviewTitle({ ...card, app: "" })).toBeUndefined();
    expect(computerUsePreviewTitle({ ...card, app: "   " })).toBeUndefined();
    // A push without a name reads as "": the label then names no app.
    expect(readComputerUsePreview({ session: "cua_1", done: false, frame })?.app).toBe("");
  });
});

describe("the card's size follows the pane", () => {
  test("small is 28% of the pane's width, between 180px and 320px", () => {
    expect(computerUsePreviewWidth(600)).toBe(180);
    expect(computerUsePreviewWidth(900)).toBe(252);
    expect(computerUsePreviewWidth(1000)).toBe(280);
    expect(computerUsePreviewWidth(2000)).toBe(320);
  });
});

describe("the card never moves the chat", () => {
  test("the column is the same with or without a card", () => {
    expect(transcriptColumn(900, column)).toEqual({ inset: 50, insetEnd: 50, width: 800 });
  });

  test("a done card goes by itself after its linger and comes back when the session runs again", () => {
    const view = "linger-view";
    // A manual clock: `wait()` runs the lingers due now.
    let due: (() => void)[] = [];
    const wait = () => {
      const run = due;
      due = [];
      for (const each of run) each();
    };
    setComputerUsePreviewLingerTimer((run) => {
      let live = true;
      due.push(() => live && run());
      return () => {
        live = false;
      };
    });
    try {
      setComputerUsePreview({ session: "cua_linger", app: "Calculator", done: false, frame }, view);
      setComputerUsePreview({ session: "cua_linger", app: "Calculator", done: true, frame }, view);
      expect(currentComputerUsePreview(view)?.done).toBe(true);
      wait();
      expect(currentComputerUsePreview(view)).toBe(null);
      // A repeated done push keeps it gone.
      setComputerUsePreview({ session: "cua_linger", app: "Calculator", done: true, frame, icon }, view);
      expect(currentComputerUsePreview(view)).toBe(null);
      // The session acts again: its card shows, and goes again once done.
      setComputerUsePreview({ session: "cua_linger", app: "Calculator", done: false, frame }, view);
      expect(currentComputerUsePreview(view)?.done).toBe(false);
      setComputerUsePreview({ session: "cua_linger", app: "Calculator", done: true, frame }, view);
      // Running again before the linger ends keeps it shown.
      setComputerUsePreview({ session: "cua_linger", app: "Calculator", done: false, frame: icon }, view);
      wait();
      expect(currentComputerUsePreview(view)?.done).toBe(false);
    } finally {
      setComputerUsePreviewLingerTimer();
      setComputerUsePreview(null, view);
    }
  });

  test("a close hides one run: the session's next run shows the card again", () => {
    const view = "rerun-view";
    try {
      setComputerUsePreview({ session: "cua_rerun", app: "Calculator", done: false, frame }, view);
      closeComputerUsePreview("cua_rerun", view);
      expect(currentComputerUsePreview(view)).toBe(null);
      // The host agrees, the run ends hidden.
      setComputerUsePreview({ session: "cua_rerun", app: "Calculator", done: true, frame, hidden: true }, view);
      expect(currentComputerUsePreview(view)).toBe(null);
      // The next turn runs again.
      setComputerUsePreview({ session: "cua_rerun", app: "Chrome", done: false, frame }, view);
      expect(currentComputerUsePreview(view)?.app).toBe("Chrome");
    } finally {
      setComputerUsePreview(null, view);
    }
  });

  test("a close survives a gone card in the same run and ends with a done one", () => {
    const view = "rerun-gone-view";
    try {
      setComputerUsePreview({ session: "cua_gone", app: "Calculator", done: false, frame }, view);
      closeComputerUsePreview("cua_gone", view);
      // Its window closed mid-run, then came back: still the same run, still closed.
      setComputerUsePreview(null, view);
      setComputerUsePreview({ session: "cua_gone", app: "Calculator", done: false, frame }, view);
      expect(currentComputerUsePreview(view)).toBe(null);
      // The run ends, the card goes, then the next run: shown.
      setComputerUsePreview({ session: "cua_gone", app: "Calculator", done: true, frame }, view);
      setComputerUsePreview(null, view);
      setComputerUsePreview({ session: "cua_gone", app: "Chrome", done: false, frame }, view);
      expect(currentComputerUsePreview(view)?.app).toBe("Chrome");
    } finally {
      setComputerUsePreview(null, view);
    }
  });

  test("a new run shows again even before the host echoed the close", () => {
    const view = "rerun-early-view";
    try {
      setComputerUsePreview({ session: "cua_rerun2", app: "Calculator", done: true, frame }, view);
      closeComputerUsePreview("cua_rerun2", view);
      expect(currentComputerUsePreview(view)).toBe(null);
      setComputerUsePreview({ session: "cua_rerun2", app: "Chrome", done: false, frame }, view);
      expect(currentComputerUsePreview(view)?.app).toBe("Chrome");
    } finally {
      setComputerUsePreview(null, view);
    }
  });

  test("a done card goes by itself after its linger and comes back when the session runs again", () => {
    const view = "linger-view";
    // A manual clock: `wait()` runs the lingers due now.
    let due: (() => void)[] = [];
    const wait = () => {
      const run = due;
      due = [];
      for (const each of run) each();
    };
    setComputerUsePreviewLingerTimer((run) => {
      let live = true;
      due.push(() => live && run());
      return () => {
        live = false;
      };
    });
    try {
      setComputerUsePreview({ session: "cua_linger", app: "Calculator", done: false, frame }, view);
      setComputerUsePreview({ session: "cua_linger", app: "Calculator", done: true, frame }, view);
      expect(currentComputerUsePreview(view)?.done).toBe(true);
      wait();
      expect(currentComputerUsePreview(view)).toBe(null);
      // A repeated done push keeps it gone.
      setComputerUsePreview({ session: "cua_linger", app: "Calculator", done: true, frame, icon }, view);
      expect(currentComputerUsePreview(view)).toBe(null);
      // The session acts again: its card shows, and goes again once done.
      setComputerUsePreview({ session: "cua_linger", app: "Calculator", done: false, frame }, view);
      expect(currentComputerUsePreview(view)?.done).toBe(false);
      setComputerUsePreview({ session: "cua_linger", app: "Calculator", done: true, frame }, view);
      // Running again before the linger ends keeps it shown.
      setComputerUsePreview({ session: "cua_linger", app: "Calculator", done: false, frame: icon }, view);
      wait();
      expect(currentComputerUsePreview(view)?.done).toBe(false);
    } finally {
      setComputerUsePreviewLingerTimer();
      setComputerUsePreview(null, view);
    }
  });

  test("a close hides one run: the session's next run shows the card again", () => {
    const view = "rerun-view";
    try {
      setComputerUsePreview({ session: "cua_rerun", app: "Calculator", done: false, frame }, view);
      closeComputerUsePreview("cua_rerun", view);
      expect(currentComputerUsePreview(view)).toBe(null);
      // The host agrees, the run ends hidden.
      setComputerUsePreview({ session: "cua_rerun", app: "Calculator", done: true, frame, hidden: true }, view);
      expect(currentComputerUsePreview(view)).toBe(null);
      // The next turn runs again.
      setComputerUsePreview({ session: "cua_rerun", app: "Chrome", done: false, frame }, view);
      expect(currentComputerUsePreview(view)?.app).toBe("Chrome");
    } finally {
      setComputerUsePreview(null, view);
    }
  });

  test("a close survives a gone card in the same run and ends with a done one", () => {
    const view = "rerun-gone-view";
    try {
      setComputerUsePreview({ session: "cua_gone", app: "Calculator", done: false, frame }, view);
      closeComputerUsePreview("cua_gone", view);
      // Its window closed mid-run, then came back: still the same run, still closed.
      setComputerUsePreview(null, view);
      setComputerUsePreview({ session: "cua_gone", app: "Calculator", done: false, frame }, view);
      expect(currentComputerUsePreview(view)).toBe(null);
      // The run ends, the card goes, then the next run: shown.
      setComputerUsePreview({ session: "cua_gone", app: "Calculator", done: true, frame }, view);
      setComputerUsePreview(null, view);
      setComputerUsePreview({ session: "cua_gone", app: "Chrome", done: false, frame }, view);
      expect(currentComputerUsePreview(view)?.app).toBe("Chrome");
    } finally {
      setComputerUsePreview(null, view);
    }
  });

  test("a new run shows again even before the host echoed the close", () => {
    const view = "rerun-early-view";
    try {
      setComputerUsePreview({ session: "cua_rerun2", app: "Calculator", done: true, frame }, view);
      closeComputerUsePreview("cua_rerun2", view);
      expect(currentComputerUsePreview(view)).toBe(null);
      setComputerUsePreview({ session: "cua_rerun2", app: "Chrome", done: false, frame }, view);
      expect(currentComputerUsePreview(view)?.app).toBe("Chrome");
    } finally {
      setComputerUsePreview(null, view);
    }
  });
});
