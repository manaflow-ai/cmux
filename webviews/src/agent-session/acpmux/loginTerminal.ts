// Keep an unsent New Tab composer alive and run the login alongside it.
export function loginTerminal(text: string, cwd?: string) {
  return { kind: "terminal", text, ...(cwd ? { cwd } : {}), run: true, keep: true, beside: true } as const;
}
