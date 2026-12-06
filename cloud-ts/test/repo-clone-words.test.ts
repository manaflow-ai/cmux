import { expect, test } from "bun:test";
import { publicGitText } from "../server/control/src/features/repos.ts";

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
