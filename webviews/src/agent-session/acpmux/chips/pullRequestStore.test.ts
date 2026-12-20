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
