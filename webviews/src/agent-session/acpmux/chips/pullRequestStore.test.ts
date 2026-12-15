import { afterEach, expect, test } from "bun:test";
import { setChipHost } from "./host";
import {
  prefetchPullRequest,
  pullRequestAnswer,
  pullRequestsVersion,
  resetPullRequestStore,
  subscribePullRequests,
} from "./pullRequestStore";

const urlOf = (number: number) => `https://github.com/example/repo/pull/${number}`;
const settle = () => new Promise<void>((resolve) => setImmediate(resolve));
const stops: (() => void)[] = [];

// The old all-links subscription accepts the callback but ignores the URL argument.
const subscribeTo: (listener: () => void, url: string) => () => void = subscribePullRequests;

afterEach(() => {
  for (const stop of stops.splice(0)) stop();
  setChipHost(undefined);
  resetPullRequestStore();
});

test("an answer wakes its link's subscribers and aggregate readers only", async () => {
  let fetchedAt = 1;
  setChipHost(async () => ({ fetchedAt, reading: false }));
  const wakes = Array.from({ length: 100 }, () => 0);
  for (let i = 0; i < wakes.length; i += 1) {
    stops.push(
      subscribeTo(
        () => {
          wakes[i] = wakes[i]! + 1;
        },
        urlOf(i + 1),
      ),
    );
  }
  let sameLink = 0;
  let all = 0;
  stops.push(subscribeTo(() => (sameLink += 1), urlOf(1)));
  stops.push(subscribePullRequests(() => (all += 1)));
  const version = pullRequestsVersion();

  prefetchPullRequest(urlOf(1));
  await settle();
  expect(wakes[0]).toBe(1);
  expect(wakes.slice(1).every((count) => count === 0)).toBe(true);
  expect(sameLink).toBe(1);
  expect(all).toBe(1);
  expect(pullRequestsVersion()).toBe(version + 1);
  const snapshot = pullRequestAnswer(urlOf(1));

  prefetchPullRequest(urlOf(1));
  await settle();
  expect(pullRequestAnswer(urlOf(1))).toBe(snapshot);
  expect(wakes[0]).toBe(1);
  expect(all).toBe(1);

  stops[0]!();
  fetchedAt += 1;
  prefetchPullRequest(urlOf(1));
  await settle();
  expect(pullRequestAnswer(urlOf(1))?.fetchedAt).toBe(fetchedAt);
  expect(wakes.every((count, index) => count === (index === 0 ? 1 : 0))).toBe(true);
  expect(sameLink).toBe(2);
  expect(all).toBe(2);
});

test("eviction and reset wake readers whose snapshots disappear", async () => {
  setChipHost(async () => ({ fetchedAt: 1, reading: false }));
  for (let i = 1; i <= 200; i += 1) prefetchPullRequest(urlOf(i));
  await settle();
  expect(pullRequestAnswer(urlOf(1))?.fetchedAt).toBe(1);
  expect(pullRequestAnswer(urlOf(200))?.fetchedAt).toBe(1);

  const changes: string[] = [];
  for (const number of [1, 2, 201, 202]) {
    stops.push(subscribeTo(() => changes.push(String(number)), urlOf(number)));
  }
  let all = 0;
  stops.push(subscribePullRequests(() => (all += 1)));
  const version = pullRequestsVersion();
  prefetchPullRequest(urlOf(201));
  await settle();
  expect(pullRequestAnswer(urlOf(1))).toBeUndefined();
  expect(pullRequestAnswer(urlOf(201))?.fetchedAt).toBe(1);
  expect([...changes].sort()).toEqual(["1", "201"]);
  expect(all).toBe(1);
  expect(pullRequestsVersion()).toBe(version + 1);

  changes.length = 0;
  resetPullRequestStore();
  expect(pullRequestAnswer(urlOf(2))).toBeUndefined();
  expect(pullRequestAnswer(urlOf(201))).toBeUndefined();
  expect([...changes].sort()).toEqual(["2", "201"]);
  expect(all).toBe(2);
  expect(pullRequestsVersion()).toBe(version + 2);
});

test("a slower fetch for link A never overwrites link B and an older fetchedAt never overwrites a newer answer", async () => {
  const resolvers = new Map<string, (value: unknown) => void>();
  setChipHost(
    (_method, params) =>
      new Promise((resolve) => {
        resolvers.set(String(params.url), resolve);
      }),
  );

  prefetchPullRequest(urlOf(10));
  prefetchPullRequest(urlOf(20));
  await settle();

  // Link B resolves first while Link A is still in flight.
  resolvers.get(urlOf(20))!({
    pullRequest: { url: urlOf(20), number: 20, title: "Link B", state: "open" },
    fetchedAt: 200,
    reading: false,
  });
  await settle();
  expect(pullRequestAnswer(urlOf(20))?.pullRequest?.title).toBe("Link B");
  expect(pullRequestAnswer(urlOf(10))).toBeUndefined();

  // Link A resolves later: it only updates Link A and never alters Link B.
  let linkBWakes = 0;
  stops.push(subscribeTo(() => (linkBWakes += 1), urlOf(20)));
  resolvers.get(urlOf(10))!({
    pullRequest: { url: urlOf(10), number: 10, title: "Link A", state: "merged" },
    fetchedAt: 100,
    reading: false,
  });
  await settle();
  expect(pullRequestAnswer(urlOf(10))?.pullRequest?.title).toBe("Link A");
  expect(pullRequestAnswer(urlOf(20))?.pullRequest?.title).toBe("Link B");
  expect(linkBWakes).toBe(0);

  // A stale response with an older fetchedAt for Link B is ignored instead of clobbering the fresher answer.
  prefetchPullRequest(urlOf(20));
  await settle();
  resolvers.get(urlOf(20))!({
    pullRequest: { url: urlOf(20), number: 20, title: "Stale Link B", state: "draft" },
    fetchedAt: 150,
    reading: false,
  });
  await settle();
  expect(pullRequestAnswer(urlOf(20))?.pullRequest?.title).toBe("Link B");
  expect(pullRequestAnswer(urlOf(20))?.fetchedAt).toBe(200);
  expect(linkBWakes).toBe(0);
});

test("in-flight requests settling after resetPullRequestStore do not pollute the cleared store", async () => {
  let resolveSlow!: (value: unknown) => void;
  setChipHost(
    () =>
      new Promise((resolve) => {
        resolveSlow = resolve;
      }),
  );
  prefetchPullRequest(urlOf(42));
  await settle();
  resetPullRequestStore();
  resolveSlow({
    pullRequest: { url: urlOf(42), number: 42, title: "Ghost", state: "open" },
    fetchedAt: 500,
    reading: false,
  });
  await settle();
  expect(pullRequestAnswer(urlOf(42))).toBeUndefined();
});

test("re-hovering a cached pull request refreshes its LRU recency so older links evict first", async () => {
  setChipHost(async () => ({ fetchedAt: 1, reading: false }));
  for (let i = 1; i <= 200; i += 1) prefetchPullRequest(urlOf(i));
  await settle();

  // Re-hover PR #1 so it moves to the most-recently-used end.
  prefetchPullRequest(urlOf(1));
  await settle();

  // Inserting PR #201 evicts PR #2 (now least recently used) and keeps PR #1 warm.
  prefetchPullRequest(urlOf(201));
  await settle();
  expect(pullRequestAnswer(urlOf(1))?.fetchedAt).toBe(1);
  expect(pullRequestAnswer(urlOf(2))).toBeUndefined();
  expect(pullRequestAnswer(urlOf(201))?.fetchedAt).toBe(1);
});
