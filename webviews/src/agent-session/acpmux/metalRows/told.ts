// What the app is told of the page beside the rows (the theme's colours, colors.ts): with a list's first batch, and again
// only once it changed, never per chunk. The page says when it may have changed (`ask`); nothing polls.
import { sameJson } from "../sameJson";

export class Told<T> {
  /** What the app was told in this list. */
  private told: T | undefined;
  private asked = false;

  /** `read`: the value now, or undefined while it cannot be known (a theme's transition still running). */
  constructor(private readonly read: () => T | undefined) {}

  /** It may have changed: the next batch reads it again. */
  ask(): void {
    this.asked = true;
  }

  /** A new list: the app has none of it. */
  forget(): void {
    this.told = undefined;
  }

  /** What the next batch carries (`first`: a list's first): the value when the app lacks it, else undefined. */
  next(first: boolean): T | undefined {
    if (!first && !this.asked) return undefined;
    const value = this.read();
    // Not known yet: the page asks again once it is.
    if (value === undefined) return undefined;
    this.asked = false;
    return this.told !== undefined && sameJson(value, this.told) ? undefined : value;
  }

  /** `value` went with a batch. */
  sent(value: T): void {
    this.told = value;
  }
}
