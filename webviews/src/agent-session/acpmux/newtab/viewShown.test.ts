import { expect, test } from "bun:test";

import { newTabViewReporter } from "./viewShown";

test("a start that leaves the New Tab view tells the host once, and a failed start tells it the view is back", () => {
  const posts: boolean[] = [];
  const report = newTabViewReporter(true, (shown) => posts.push(shown));
  report(true);
  expect(posts).toEqual([]);
  report(false);
  report(false);
  expect(posts).toEqual([false]);
  report(true);
  expect(posts).toEqual([false, true]);
});

test("a page that mounts as a chat says nothing until it draws a New Tab view", () => {
  const posts: boolean[] = [];
  const report = newTabViewReporter(false, (shown) => posts.push(shown));
  report(false);
  expect(posts).toEqual([]);
  report(true);
  expect(posts).toEqual([true]);
});
