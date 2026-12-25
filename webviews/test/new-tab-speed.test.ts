import { expect, test } from "bun:test";
import { pendingSpeed } from "../src/agent-session/acpmux/pendingSpeed";
import { noChat } from "../src/gallery/fixtures/acpmux";

test("new-tab speed controls use both advertised tiers before a session exists", () => {
  const snapshot = noChat();
  snapshot.summary = { sessionId: "", harness: "codex", model: "m" };
  snapshot.catalog = [
    {
      id: "codex",
      name: "Codex",
      models: [
        {
          id: "m",
          serviceTiers: [
            { id: "priority", name: "Fast" },
            { id: "ultrafast", name: "Ultrafast" },
          ],
        },
      ],
    },
  ];
  expect(pendingSpeed(snapshot)?.options.map((option) => option.value)).toEqual(["default", "priority", "ultrafast"]);
  snapshot.catalog[0]!.models[0]!.serviceTiers = undefined;
  expect(pendingSpeed(snapshot)).toBeUndefined();
});

test("a new tab keeps the reported tiers through the daemon catalog and the picker", async () => {
  const { mergeModelCatalog } = await import("../src/agent-session/acpmux/modelCatalog");
  const { buildPickerCatalog } = await import("../src/agent-session/acpmux/modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("../src/agent-session/acpmux/bundledModelCatalog");
  const snapshot = noChat();
  const model = "gpt-6.2-sol";
  snapshot.summary = { sessionId: "", harness: "codex", model };
  const tiers = ["priority", { id: "ultrafast", name: "Ultrafast" }];
  snapshot.catalog = mergeModelCatalog(
    { harnesses: { codex: { family: "codex" } } },
    {
      harnesses: [
        {
          harness: "codex",
          models: [{ id: model, fast: true, serviceTiers: [...tiers, null, {}] }],
        },
      ],
    },
  );
  const picker = buildPickerCatalog({ catalog: BUNDLED_MODEL_CATALOG, acpmux: snapshot.catalog });
  const row = picker.harnesses.find((entry) => entry.id === "codex")!.models.find((entry) => entry.id === model);
  expect(row?.serviceTiers).toEqual(tiers);
  expect(pendingSpeed(snapshot, row)?.options.map(({ value }) => value)).toEqual(["default", "priority", "ultrafast"]);
});
