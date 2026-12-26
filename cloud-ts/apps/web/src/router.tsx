import { type AnchorHTMLAttributes, type MouseEvent, useSyncExternalStore } from "react";

// A history router in one file: a path, a match function and a link. The server serves the
// page shell for `/`, `/t/:id` and `/app/*`, so every page lives under one of those.

const listeners = new Set<() => void>();
const path = () => (typeof location === "undefined" ? "/" : location.pathname);

if (typeof window !== "undefined") window.addEventListener("popstate", () => listeners.forEach((l) => l()));

export function navigate(to: string, opts: { replace?: boolean } = {}) {
  if (to === path()) return;
  if (opts.replace) history.replaceState(null, "", to);
  else history.pushState(null, "", to);
  listeners.forEach((l) => l());
}

export function usePath(): string {
  return useSyncExternalStore(
    (l) => {
      listeners.add(l);
      return () => listeners.delete(l);
    },
    path,
    () => "/",
  );
}

/** `match("/app/machines/:id", "/app/machines/m_1")` gives `{ id: "m_1" }`; a trailing `*` takes the rest. */
export function match(pattern: string, pathname: string): Record<string, string> | null {
  const a = pattern.split("/").filter(Boolean);
  const b = pathname.split("/").filter(Boolean);
  const params: Record<string, string> = {};
  for (let i = 0; i < a.length; i++) {
    const p = a[i]!;
    if (p === "*") {
      params.rest = b.slice(i).join("/");
      return params;
    }
    const v = b[i];
    if (v === undefined) return null;
    if (p.startsWith(":")) {
      try {
        params[p.slice(1)] = decodeURIComponent(v);
      } catch {
        return null; // an address somebody typed or cut
      }
    } else if (p !== v) return null;
  }
  return a.length === b.length ? params : null;
}

export function Link({ to, onClick, ...rest }: { to: string } & AnchorHTMLAttributes<HTMLAnchorElement>) {
  return (
    <a
      {...rest}
      href={to}
      onClick={(e: MouseEvent<HTMLAnchorElement>) => {
        onClick?.(e);
        if (e.defaultPrevented || e.button !== 0 || e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
        e.preventDefault();
        navigate(to);
      }}
    />
  );
}
