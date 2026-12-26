// The local app's credential. The hosted build puts hosted/credential.ts in the place of this file
// (scripts/build-hosted.ts), so nothing here is in it.

const TOKEN_KEY = "cloud-ts.token";

/** The API token: `?token=` once (then kept in this browser), else what was saved before. */
export function token(): string | null {
  try {
    const q = new URLSearchParams(location.search).get("token");
    if (q) {
      localStorage.setItem(TOKEN_KEY, q);
      return q;
    }
    return localStorage.getItem(TOKEN_KEY);
  } catch {
    return null;
  }
}

export function setToken(t: string | null) {
  try {
    if (t) localStorage.setItem(TOKEN_KEY, t);
    else localStorage.removeItem(TOKEN_KEY);
  } catch {}
}
