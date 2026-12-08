import { expect, test } from "bun:test";
import { cloneFailureText, publicGitText } from "../server/control/src/features/repos.ts";

// A failed clone's reason is git's own last lines, shown on the start card. A machine reaches GitHub through its
// own cache on a loopback port, and the card read "repository 'http://127.0.0.1:47380/github.com/acme/nope.git/'
// not found": an address nobody can open, where the repository's own belongs.

test("a clone's failure names the repository on GitHub, never the machine's own cache", () => {
  expect(publicGitText("fatal: repository 'http://127.0.0.1:47380/github.com/acme/nope.git/' not found")).toBe("fatal: repository 'https://github.com/acme/nope.git/' not found");
  expect(publicGitText("fatal: unable to access 'http://127.0.0.1:47380/acme/nope/': The requested URL returned error: 502")).toBe(
    "fatal: unable to access 'https://github.com/acme/nope/': The requested URL returned error: 502",
  );
  expect(publicGitText("remote: http://localhost:47380/github.com/a/b and http://[::1]:9/a/b")).toBe("remote: https://github.com/a/b and https://github.com/a/b");
});

test("a login in a URL and a token in the text are left out", () => {
  expect(publicGitText("fatal: Authentication failed for 'https://x-access-token:ghs_abcdefghijklmnopqrstuvwxyz0123@github.com/acme/app.git/'")).toBe(
    "fatal: Authentication failed for 'https://github.com/acme/app.git/'",
  );
  expect(publicGitText("bad credentials: ghp_abcdefghijklmnopqrstuvwxyz0123456789 and github_pat_11ABCDEFG0abcdefghijklmn_xyz")).toBe("bad credentials: (token) and (token)");
  expect(publicGitText("fatal: could not read from 'https://github.com/acme/app.git'")).toBe("fatal: could not read from 'https://github.com/acme/app.git'");
});

// The start card of a clone that failed says where the repository is and what the person can do about it. GitHub
// answers "not found" for a repository that is not there and for one the login cannot read, so both are said.

const acme = { url: "https://github.com/acme/nope.git", owner: "acme", name: "nope" };

test("a repository that is missing or out of the login's reach is named on github.com, with which of the two a person can fix", () => {
  const raw = "clone failed: Cloning into '/home/cmux/work/nope.clone-1'...\nremote: Repository not found.\nfatal: repository 'http://127.0.0.1:47380/github.com/acme/nope.git/' not found";
  const withLogin = cloneFailureText(acme, raw, { credential: true });
  expect(withLogin.startsWith("github.com/acme/nope was not found: it does not exist, or the GitHub account connected to cmux Cloud cannot read it.")).toBe(true);
  expect(withLogin).toContain("fatal: repository 'https://github.com/acme/nope.git/' not found");
  expect(withLogin).not.toContain("127.0.0.1");
  const without = cloneFailureText(acme, raw, { credential: false });
  expect(without).toContain("it is private and no GitHub account went with this chat");
  expect(without).toContain("Settings > Cloud");
});

test("a clone that needs a login, one the network stopped and one that ran out of time each say so", () => {
  expect(cloneFailureText(acme, "clone failed: fatal: could not read Username for 'https://github.com': terminal prompts disabled", { credential: false })).toContain(
    "github.com/acme/nope refused the clone: it needs a GitHub login and none went with this chat",
  );
  expect(cloneFailureText(acme, "clone failed: fatal: Authentication failed for 'https://github.com/acme/nope.git/'", { credential: true })).toContain("has no access to it, or its login ran out");
  expect(cloneFailureText(acme, "clone failed: fatal: unable to access 'https://github.com/acme/nope.git/': Could not resolve host: github.com", { credential: true })).toContain(
    "github.com/acme/nope could not be reached from the machine",
  );
  // The machine stopped a git that hung, or the machine itself never answered.
  expect(cloneFailureText(acme, "clone failed: Cloning into 'x'...\n[timed out after 600 s]", { credential: true })).toBe(
    "github.com/acme/nope did not finish cloning within 15 minutes: the machine could not reach github.com, or the repository is very large. Send again to retry.",
  );
  expect(cloneFailureText(acme, "repo/ensure timed out", { credential: true, timeoutMs: 120_000 })).toContain("did not finish cloning within 2 minutes");
  expect(cloneFailureText(acme, "repo/ensure timed out: the machine did not connect", { credential: true })).toBe(
    "github.com/acme/nope was not cloned: the Cloud machine stopped answering before the clone began. Send again to retry.",
  );
  expect(cloneFailureText({ url: "http://127.0.0.1:47380/github.com/acme/nope.git", owner: "acme", name: "nope" }, "clone failed: remote: Repository not found.", { credential: true })).toStartWith("github.com/acme/nope was not found");
  // Anything else keeps git's words, with the repository named.
  expect(cloneFailureText(acme, "checkout nope-branch failed: error: pathspec 'nope-branch' did not match", { credential: true })).toBe(
    "github.com/acme/nope: checkout nope-branch failed: error: pathspec 'nope-branch' did not match",
  );
  expect(cloneFailureText({ url: "git@ghe.example.com:acme/nope.git", owner: "acme", name: "nope" }, "clone failed: remote: Repository not found.", { credential: true })).toContain("ghe.example.com/acme/nope was not found");
});
