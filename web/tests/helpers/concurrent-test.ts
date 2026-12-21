import { test as bunTest } from "bun:test";

type ConcurrentTest = typeof bunTest & { concurrent?: typeof bunTest };

/**
 * Bun 1.4+ supports `test.concurrent` at runtime, though `@types/bun` in this
 * package does not yet declare the property on `TestFunction`.
 */
export const concurrentTest: typeof bunTest =
  (bunTest as ConcurrentTest).concurrent ?? bunTest;
