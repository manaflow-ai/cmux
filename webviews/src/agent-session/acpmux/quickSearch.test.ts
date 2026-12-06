// The compact model menu's search at ten times Lawrence's router lists (cmux#74194: "o" and "op" over
// about 11,000 models took 14 ms a key on a fast runner). A key's matches are counted and grouped for
// every model, but a row (a QuickModel) is made only where the menu reads one: the window it draws, a
// dozen rows, never a router harness's thousands.
import { describe, expect, test } from "bun:test";
import routers from "../../../test/fixtures/lawrence-router-models.json";
import type { HarnessChoice } from "./modelPickerModel";
import { parseQuery } from "./modelQuery";
import { ModelSearchIndex } from "./modelSearch";
import {
  leadRoute,
  searchModelList,
  searchSectionGroups,
  twinRows,
  type QuickFamily,
  type QuickModel,
} from "./quickModelMenuModel";
import {
  choiceClasses,
  groupedChoices,
  quickSearchRows,
  quickSearchSections,
  type ModelChoice,
  type QuickRowReads,
} from "./quickSearch";

/** Each router list ten times over, as the keystroke bench's catalog ×10 (model-menu.case.tsx `routed`). */
const routed = (ids: readonly string[], copies: number): ModelChoice[] =>
  Array.from({ length: copies }, (_, copy) =>
    ids.map((id) => {
      const model = copy === 0 ? id : `${id}-copy${copy}`;
      return { id: model, name: model };
    }),
  ).flat();

function catalog(copies: number, grouped = false) {
  const harness = (id: string, name: string, ids: readonly string[]) => ({
    entry: { id, ids: [id], name, models: [], pickable: true } as HarnessChoice,
    models: routed(ids, copies),
  });
  const list = [
    harness("opencode", "OpenCode", routers.opencode),
    harness("pi", "Pi", routers.pi),
    harness("omp", "oh-my-pi", routers.pi),
  ];
  const modelsOf = new Map(list.map(({ entry, models }) => [entry, models]));
  const entries = list.map(({ entry }) => entry);
  const index = new ModelSearchIndex(
    entries,
    (entry) => modelsOf.get(entry)!,
    (entry) => entry.name,
  );
  const reads: QuickRowReads = {
    harness: "pi",
    model: undefined,
    harnessFixed: false,
    fastText: "Fast",
    signInNoteFor: () => undefined,
    needsSetup: () => false,
    classes: new Map(
      entries.map((entry) => {
        const models = modelsOf.get(entry)!;
        return [entry, choiceClasses(models, undefined, grouped ? groupedChoices(models, undefined) : undefined)];
      }),
    ),
  };
  return { index, reads };
}

const keyOf = (row: QuickModel) => `${row.family}\u0000${row.id}`;

describe("compact menu search over 11,000 models", () => {
  test("reading the drawn entries of a key makes their rows, not every match's", () => {
    const { index, reads } = catalog(10);
    for (const query of ["o", "op"]) {
      const typed = parseQuery(query, new Set());
      const sections = quickSearchSections(index.matches(typed), typed, reads);
      const list = searchModelList(searchSectionGroups(sections, [], undefined));
      expect(list.rowCount, `"${query}" matches thousands`).toBeGreaterThan(1000);
      // The window at the top and one deep in the list: 30 entries each, their keys and twins, as
      // ListWindow and the rows read them.
      for (const from of [0, Math.floor(list.count / 2)])
        for (let at = from; at < from + 30; at++) {
          const entry = list.entry(at);
          expect(list.key(at)).toBe("group" in entry ? `group\u0000${entry.group.id}` : keyOf(entry.model));
          if ("model" in entry) list.twin(entry.row);
        }
      let made = 0;
      for (let at = 0; at < list.count; at++) if (!list.heading(at) && list.known(at) !== undefined) made += 1;
      expect(made, `rows "${query}" made to draw 60 entries`).toBeLessThanOrEqual(60);
    }
  });

  test("rows made one at a time are the rows, order and twins of every match made at once", () => {
    const { index, reads } = catalog(10);
    for (const query of ["o", "op", "pi", "gpt 5"]) {
      const typed = parseQuery(query, new Set());
      const all = quickSearchRows(index.matches(typed), typed, reads);
      // A fresh catalog, so nothing above is reused.
      const fresh = catalog(10);
      const sections = quickSearchSections(fresh.index.matches(typed), typed, fresh.reads);
      const groups = searchSectionGroups(sections, [], undefined);
      const list = searchModelList(groups);
      expect(list.rowCount).toBe(all.length);
      const read: QuickModel[] = [];
      const twins: boolean[] = [];
      for (let row = 0; row < list.rowCount; row++) {
        read.push(list.row(row)!);
        twins.push(list.twin(row));
      }
      expect(read).toEqual(all);
      const families = [...new Set(all.map((row) => row.family))];
      const expected = twinRows(
        families.map((family) => ({ id: family, name: family, rows: all.filter((row) => row.family === family) })),
      );
      expect(twins).toEqual(all.map((row) => expected.has(row)));
    }
  });

  // The menu's tab and its search's classes read one grouping of a harness's models (ModelPicker
  // `groupedFor`): a list's groups are its classes' own, so the classes made from the list's groups list
  // what classes grouped one by one list (cmux#74194: each grouped a router's thousands again).
  test("classes made from the list's own groups list the rows, order and twins of classes grouped one by one", () => {
    for (const query of ["o", "op", "pi", "gpt 5", "claude"]) {
      const typed = parseQuery(query, new Set());
      const read = (grouped: boolean) => {
        const { index, reads } = catalog(10, grouped);
        const list = searchModelList(
          searchSectionGroups(quickSearchSections(index.matches(typed), typed, reads), [], undefined),
        );
        const rows: QuickModel[] = [];
        const twins: boolean[] = [];
        for (let row = 0; row < list.rowCount; row++) {
          rows.push(list.row(row)!);
          twins.push(list.twin(row));
        }
        return { count: list.count, rows, twins };
      };
      const one = read(false);
      const shared = read(true);
      expect(shared.count, query).toBe(one.count);
      expect(shared.rows, query).toEqual(one.rows);
      expect(shared.twins, query).toEqual(one.twins);
    }
  });

  // Each render of the rail asks every tab for its lead route (QuickModelColumns), and so whether each
  // route lists a model it can pick. A copy of a router's whole list for that question was most of what
  // a key allocated at this size: 0.5 MB a key, a major collection within 15 keys (cmux#74194).
  test("a tab's lead route reads a router's models in place, not a copy of every one", () => {
    let reads = 0;
    const counted = <T extends object>(list: T[]): T[] =>
      new Proxy(list, {
        get(target, key, receiver) {
          if (typeof key === "string" && /^\d+$/u.test(key)) reads += 1;
          return Reflect.get(target, key, receiver);
        },
      });
    const route = (id: string, name: string): QuickFamily => ({
      id,
      name,
      models: counted(
        routed(routers.pi, 10).map((model): QuickModel => ({ id: model.id, name: model.name, family: id })),
      ),
      more: counted([]),
    });
    const tab = { key: "pi", name: "Pi", routes: [route("pi", "Pi"), route("omp", "oh-my-pi")] };
    expect(tab.routes[0]!.models.length).toBeGreaterThan(1000);
    expect(leadRoute(tab, undefined).id).toBe("pi");
    expect(reads, "models read to find a tab's lead route").toBeLessThanOrEqual(8);
  });
});

describe("a key's classes", () => {
  // Each match's class was a Map lookup by the model, ten thousand on "op" over a catalog ten times
  // Lawrence's (cmux#74194); a search row knows its model's place in its harness's list, and the classes
  // are numbered by place.
  test("are read by the matches' places, not looked up by model", () => {
    const { index, reads } = catalog(10);
    const typed = parseQuery("op", new Set());
    const found = index.matches(typed);
    expect(found.length).toBeGreaterThan(9_000);
    const get = Map.prototype.get;
    let lookups = 0;
    Map.prototype.get = function (this: Map<unknown, unknown>, key: unknown) {
      lookups += 1;
      return get.call(this, key);
    };
    try {
      quickSearchSections(found, typed, reads);
    } finally {
      Map.prototype.get = get;
    }
    expect(lookups, "Map lookups to group a key's matches").toBeLessThan(found.length / 2);
  });

  // A key ordered each of a harness's matches by its version key, strength and line, each read from a map:
  // three lookups or more for each of a router's 4,000 matches of "op" (cmux#74194). They are read from the
  // harness's rank table, made once for the catalog.
  test("are ordered without a lookup for each match", () => {
    const { index, reads } = catalog(10);
    const first = (query: string) => {
      const typed = parseQuery(query, new Set());
      const sections = quickSearchSections(index.matches(typed), typed, reads);
      return { section: sections[0]!, list: searchModelList(searchSectionGroups(sections, [], undefined)) };
    };
    // "o" orders the first harness's matches first, as the menu's first key does.
    first("o").list.row(0);
    const { section, list } = first("op");
    expect(section.size).toBeGreaterThan(1_000);
    const get = Map.prototype.get;
    let lookups = 0;
    Map.prototype.get = function (this: Map<unknown, unknown>, key: unknown) {
      lookups += 1;
      return get.call(this, key);
    };
    try {
      list.row(0);
    } finally {
      Map.prototype.get = get;
    }
    expect(lookups, `Map lookups to order ${section.size} matches`).toBeLessThan(section.size / 2);
  });

  test("read for a list in another place give the rows and twins of the classes' own list", () => {
    for (const query of ["o", "op", "pi", "claude"]) {
      const typed = parseQuery(query, new Set());
      const read = (shift: boolean) => {
        const { index, reads } = catalog(10);
        const classes = new Map(
          [...reads.classes!].map(([entry, known]) => {
            if (!shift) return [entry, known] as const;
            // The same classes, read from a list with one more model first: no match's place is its own.
            const extra = { id: `extra/${entry.id}`, name: `extra ${entry.id}` };
            return [entry, choiceClasses([extra, ...known.models], undefined)] as const;
          }),
        );
        const list = searchModelList(
          searchSectionGroups(quickSearchSections(index.matches(typed), typed, { ...reads, classes }), [], undefined),
        );
        const rows: QuickModel[] = [];
        const twins: boolean[] = [];
        for (let row = 0; row < list.rowCount; row++) {
          rows.push(list.row(row)!);
          twins.push(list.twin(row));
        }
        return { count: list.count, rows, twins };
      };
      const own = read(false);
      const shifted = read(true);
      expect(shifted.count, query).toBe(own.count);
      expect(shifted.rows, query).toEqual(own.rows);
      expect(shifted.twins, query).toEqual(own.twins);
    }
  });
});

// Two rows of one provider for one model are one offer of their group (modelVariants.ts): the group kept one
// of them in `offers`, and the other was in no group. A search that matched both (a class matched in part)
// listed it as nothing, and ordering it threw (cmux#74194 review).
describe("models a group joined twice from one provider", () => {
  const harness = { id: "pi", ids: ["pi"], name: "Pi", models: [], pickable: true } as HarnessChoice;
  const models: ModelChoice[] = [
    { id: "openrouter/qwen3-coder", name: "openrouter/qwen3-coder" },
    { id: "openrouter/qwen/qwen3-coder", name: "openrouter/qwen/qwen3-coder" },
    { id: "groq/qwen3-coder", name: "groq/qwen3-coder" },
    { id: "groq/llama-4", name: "groq/llama-4" },
  ];
  const read = (query: string) => {
    const index = new ModelSearchIndex(
      [harness],
      () => models,
      (entry) => entry.name,
    );
    const reads: QuickRowReads = {
      harness: "pi",
      model: undefined,
      harnessFixed: false,
      fastText: "Fast",
      signInNoteFor: () => undefined,
      needsSetup: () => false,
      classes: new Map([[harness, choiceClasses(models, undefined, groupedChoices(models, undefined))]]),
    };
    const typed = parseQuery(query, new Set());
    const sections = quickSearchSections(index.matches(typed), typed, reads);
    const list = searchModelList(searchSectionGroups(sections, [], undefined));
    const rows: QuickModel[] = [];
    for (let row = 0; row < list.rowCount; row++) rows.push(list.row(row)!);
    return { size: sections[0]?.size ?? 0, rows };
  };

  test("list each a row, matched in part or whole", () => {
    for (const query of ["openrouter", "qwen", "coder", "groq"]) {
      const { size, rows } = read(query);
      expect(rows.length, query).toBe(size);
      for (const row of rows) expect(row?.id, query).toBeString();
    }
    // Both openrouter rows are one row of the qwen3-coder group.
    expect(read("openrouter").rows.map((row) => row.name)).toEqual([read("qwen").rows[0]!.name]);
  });
});

// The running model's row is found on each key (QuickModelColumns `runningIndex`): a harness whose matches
// do not list it made every one of its thousands of rows to learn so (cmux#74194 review).
describe("finding the running model's row", () => {
  test("makes no row of a harness that lists no model of it", () => {
    const { index, reads } = catalog(10);
    const typed = parseQuery("op", new Set());
    const list = searchModelList(
      searchSectionGroups(quickSearchSections(index.matches(typed), typed, reads), [], undefined),
    );
    const made = () => {
      let count = 0;
      for (let at = 0; at < list.count; at++) if (!list.heading(at) && list.known(at) !== undefined) count += 1;
      return count;
    };
    const before = made();
    const absent = "no/such-model";
    const found = list.findRow(
      (row) => row.family === "pi" && row.id === absent,
      "pi",
      (model) => model.id === absent,
    );
    expect(found).toBe(-1);
    expect(made() - before, "rows made to find a model no match is").toBe(0);
    // A model the harness lists is still found, at its row.
    const first = list.row(0)!;
    expect(
      list.findRow(
        (row) => row.id === first.id,
        first.family,
        (model) => model.id === first.id,
      ),
    ).toBe(0);
  });
});
