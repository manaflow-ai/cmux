// The hosted app has no credential: its origin keeps the session in a cookie the page cannot read.
export const token = (): string | null => null;
export const setToken = (_: string | null): void => {};
