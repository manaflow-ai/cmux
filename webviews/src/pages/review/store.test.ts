import { describe, expect, it } from "vitest";
import type { PageClient } from "../shared/pageClient";
import { MOCK_CARDS, MockReviewProvider } from "./mockProvider";
import { ReviewStore, queryFrom } from "./store";
import { ReviewOps } from "./types";

/** The mock provider, recording every call. */
function recording(): { client: PageClient; calls: { op: string; params: unknown }[] } {
  const inner = new MockReviewProvider();
  const calls: { op: string; params: unknown }[] = [];
  const client: PageClient = {
    call: async <R>(op: string, params: unknown) => {
      calls.push({ op, params });
      return inner.call<R>(op, params);
    },
    subscribe: async () => () => {},
    handle: () => () => {},
  };
  return { client, calls };
}

describe("review store", () => {
  it("reads ?prs= as the inbox's pull requests", () => {
    expect(queryFrom("?prs=83873,%2383793 82886&base=feat-cmux-next")).toEqual({
      base: "feat-cmux-next",
      prs: [83873, 83793, 82886],
    });
    expect(queryFrom("?mock")).toEqual({});
  });

  it("selects the first card and moves with j/k bounds", async () => {
    const { client } = recording();
    const store = new ReviewStore(client, {}, "list");
    await store.start();
    expect(store.getSnapshot().selected).toBe(MOCK_CARDS[0]!.number);
    store.move(-1);
    expect(store.getSnapshot().selected).toBe(MOCK_CARDS[0]!.number);
    store.move(99);
    expect(store.getSnapshot().selected).toBe(MOCK_CARDS.at(-1)!.number);
  });

  it("ships the head the card showed, from the app, and shows a refusal once", async () => {
    const { client, calls } = recording();
    const store = new ReviewStore(client, {}, "list");
    await store.start();
    const card = MOCK_CARDS[0]!;
    await store.act(card.number, "ship");
    const acts = calls.filter((c) => c.op === ReviewOps.act);
    expect(acts).toHaveLength(1);
    expect(acts[0]!.params).toMatchObject({ pr: card.number, action: "ship", head: card.head, via: "app" });
    const state = store.getSnapshot().acts[card.number];
    expect(state).toMatchObject({ pending: false, ok: false });
    expect(state?.line).toContain("no ship command");
  });

  it("loads only the chosen card's media", async () => {
    const { client, calls } = recording();
    const store = new ReviewStore(client, {}, "list");
    await store.start();
    const urls = calls.filter((c) => c.op === ReviewOps.media).map((c) => (c.params as { url: string }).url);
    expect(urls).toEqual(MOCK_CARDS[0]!.media.map((m) => m.url));
  });

  it("focus mode moves on after Not now", async () => {
    const { client } = recording();
    const store = new ReviewStore(client, {}, "focus");
    await store.start();
    await store.act(MOCK_CARDS[0]!.number, "later");
    expect(store.getSnapshot().selected).toBe(MOCK_CARDS[1]!.number);
  });
});
