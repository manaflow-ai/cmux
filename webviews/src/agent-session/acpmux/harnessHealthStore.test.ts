import { afterEach, expect, mock, test } from "bun:test";
import { notifyHarnessHealthChanged, resetHarnessHealthForTests, subscribeHarnessHealth } from "./harnessHealthStore";

const unsubscribers: Array<() => void> = [];

afterEach(() => {
  for (const unsubscribe of unsubscribers.splice(0)) unsubscribe();
  resetHarnessHealthForTests();
});

test("one successful update invalidates every open chat", () => {
  const firstChat = mock();
  const secondChat = mock();
  unsubscribers.push(subscribeHarnessHealth(firstChat), subscribeHarnessHealth(secondChat));

  notifyHarnessHealthChanged();

  expect(firstChat).toHaveBeenCalledTimes(1);
  expect(secondChat).toHaveBeenCalledTimes(1);
});
