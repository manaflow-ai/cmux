import { describe, expect, test } from "bun:test";
import { DEV_KNOBS_NO_CATALOG, normalizeDevKnobs } from "../src/pages/debug-settings/store";

describe("normalizeDevKnobs", () => {
  test("an app FFI without the dev knobs ops draws no knobs and says why", () => {
    // What the app passes through when Rust answers `devKnobs.catalog` and `devKnobs.read` with an error.
    const knobs = normalizeDevKnobs({
      catalog: { error: "unknown op" } as never,
      read: { error: "unknown op" } as never,
      processes: [],
      notes: [],
      profile: "default",
      file: null,
    });
    expect(knobs.catalog.sections).toEqual([]);
    expect(knobs.catalog.presets).toEqual([]);
    expect(knobs.read.changed).toEqual({});
    expect(knobs.read.preset).toBeNull();
    expect(knobs.notes).toEqual([DEV_KNOBS_NO_CATALOG]);
  });

  test("a full state passes through", () => {
    const knobs = normalizeDevKnobs({
      catalog: { version: 1, sections: [{ id: "load", title: "Load", knobs: [] }], presets: [] },
      read: { values: { a: 1 }, changed: {}, preset: "off", active: false, problems: [] },
      processes: [{ id: "load", running: true, pid: 4 }],
      notes: ["n"],
      profile: "fresh-1",
      file: "/f",
    });
    expect(knobs.catalog.sections.length).toBe(1);
    expect(knobs.read.preset).toBe("off");
    expect(knobs.notes).toEqual(["n"]);
    expect(knobs.processes[0]?.pid).toBe(4);
    expect(knobs.profile).toBe("fresh-1");
  });
});
