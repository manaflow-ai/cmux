declare module "bun:test" {
  type TestCallback = () => unknown | Promise<unknown>;
  type LifecycleHook = (fn: TestCallback, timeout?: number) => void;
  type TestFunction = {
    (name: string, fn: TestCallback, timeout?: number | { timeout?: number }): void;
    only: TestFunction;
    skip: TestFunction;
    todo: (name: string) => void;
    each: <Value>(values: readonly Value[]) => (
      name: string,
      fn: (...args: Value extends readonly unknown[] ? [...Value] : [Value]) => unknown | Promise<unknown>,
      timeout?: number,
    ) => void;
  };
  type MatcherFunction = (...args: unknown[]) => unknown;
  type Matchers = Record<string, MatcherFunction> & {
    not: Matchers;
    rejects: Matchers;
    resolves: Matchers;
  };
  type MockFunction<T extends (...args: never[]) => unknown> = T & {
    mockImplementation: (implementation: T) => MockFunction<T>;
    mock: { calls: Parameters<T>[] };
    mockClear: () => void;
    mockResolvedValue: (value: unknown) => void;
  };
  type Mock = {
    // `never[]` (not `unknown[]`) so a typed implementation such as
    // `(input: AlertInput) => Promise<AlertResult>` infers T exactly instead of
    // widening to the constraint and failing assignment back to that type.
    (): MockFunction<(...args: unknown[]) => unknown>;
    <T extends (...args: never[]) => unknown>(
      implementation: T,
    ): MockFunction<T>;
    module: (specifier: string, factory: () => unknown) => void;
  };
  type SpiedFunction<T extends (...args: never[]) => unknown> = T & {
    mock: { calls: Parameters<T>[] };
    mockRestore: () => void;
    mockImplementation: (implementation: (...args: Parameters<T>) => ReturnType<T>) => SpiedFunction<T>;
  };

  export const afterAll: LifecycleHook;
  export const afterEach: LifecycleHook;
  export const beforeAll: LifecycleHook;
  export const beforeEach: LifecycleHook;
  export const describe: TestFunction;
  export const expect: {
    (actual: unknown): Matchers;
    objectContaining: (value: unknown) => unknown;
    arrayContaining: (value: readonly unknown[]) => unknown;
    stringContaining: (value: string) => unknown;
  };
  export const mock: Mock;
  export const setSystemTime: (time?: Date | number) => void;
  export const setDefaultTimeout: (milliseconds: number) => void;
  export const spyOn: <T extends object, K extends keyof T>(
    target: T,
    method: K,
  ) => SpiedFunction<Extract<T[K], (...args: never[]) => unknown>>;
  export const test: TestFunction;
}

/**
 * The Bun globals the tests use. Every Bun API a test calls is declared here: a test that calls one this leaves out
 * fails `bun run typecheck` for every web PR (cmux#65993 merged `Bun.spawnSync` without it).
 */
declare const Bun: {
  TOML: { parse(input: string): unknown };
  spawnSync(
    cmd: string[],
    options?: { cwd?: string; env?: Record<string, string | undefined>; stdin?: unknown; stdout?: unknown; stderr?: unknown },
  ): { exitCode: number | null; success: boolean; stdout: { toString(): string }; stderr: { toString(): string } };
};
