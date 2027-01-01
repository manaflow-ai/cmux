// Name every GitHub API request a Node or Bun process makes, for REST budget attribution (see env.sh).
//
// Loaded into JavaScript action steps (`uses: actions/...`) by the loader in each workflow's NODE_OPTIONS, from
// $RUNNER_TEMP/api-call-log/js (env.sh copies it there in the first bash step), so those steps log their
// api.github.com calls like Python's (sitecustomize.py) and
// gh's (the gh shim) do: one `gh-call` line per response (the format scripts/ci/gh_call_log.py reads) with the method,
// the path with ids folded and no query string, the X-RateLimit-Resource/Used/Remaining/Reset headers, the script's
// file name and `tok=`: the first 8 hex digits of the SHA-256 of the credential in the Authorization header, never
// the credential. Before this file, calls from Node and Bun scripts reached the job token's hour with no line at all.
// It wraps globalThis.fetch and node:https request/get, makes no request of its own, and nothing it does can throw
// into the caller or change what the caller sees.
"use strict";
(() => {
  try {
    if (globalThis.__apiCallLogInstalled) return;
    globalThis.__apiCallLogInstalled = true;
    const sink = process.env.API_CALL_LOG_SINK || "";
    // No env.sh: a JS action the runner starts itself (`uses: actions/...`), on an owned runner that puts this file in
    // its own NODE_OPTIONS (cmux-ci owned-runners; the runner refuses NODE_OPTIONS from GITHUB_ENV, so a workflow
    // cannot). That process's stderr is the step's log, so the line goes there. Outside Actions: nothing.
    const toStderr = !sink && process.env.GITHUB_ACTIONS === "true";
    if (!sink && !toStderr) return;
    const fs = require("fs");
    const path = require("path");
    const crypto = require("crypto");
    const HOSTS = new Set(["api.github.com", "uploads.github.com"]);
    const pending = path.join(process.env.API_CALL_LOG_DIR || "/nonexistent", "pending.log");
    const runtime = typeof Bun !== "undefined" ? "bun" : "node";
    const script = (path.basename(process.argv[1] || "-").replace(/[^A-Za-z0-9_.-]/g, "").slice(0, 64)) || "-";
    const secretish = /gh[pousr]_|github_pat_/;
    const segment = /^[A-Za-z0-9_.:{}-]{1,100}$/;

    const fold = (p) => {
      p = String(p || "/").split("?", 1)[0].split("#", 1)[0];
      const out = [];
      for (const part of p.split("/")) {
        if (!part) continue;
        if (/^[0-9]+$/.test(part)) out.push("{n}");
        else if (/^[0-9a-f]{40}$/.test(part)) out.push("{sha}");
        else if (secretish.test(part) || !segment.test(part)) out.push("{x}");
        else out.push(part);
      }
      return "/" + out.join("/");
    };
    const clean = (v) => String(v == null ? "" : v).split(/\s+/).filter(Boolean).join(" ") || "-";
    const fingerprint = (value) => {
      // "token X", "Bearer X" or "Basic base64(x-access-token:X)": a hash of the credential, never it.
      const raw = String(value || "").trim();
      const parts = raw.split(/\s+/);
      const cred = parts.length > 1 ? raw.slice(raw.indexOf(parts[1])).trim() : raw;
      return cred ? crypto.createHash("sha256").update(cred, "utf8").digest("hex").slice(0, 8) : "none";
    };
    const write = (text) => {
      if (toStderr) {
        try { fs.writeSync(2, text); } catch {}
        return;
      }
      let target = sink;
      if (target.startsWith("/proc/")) {
        try {
          if (fs.readlinkSync(target) !== (process.env.API_CALL_LOG_PIPE || "")) target = pending;
        } catch {
          target = pending;
        }
      }
      for (const p of [target, pending]) {
        try {
          fs.appendFileSync(p, text, { mode: 0o600 });
          return;
        } catch {}
      }
    };
    const log = (method, urlPath, status, get, tok, via) => {
      try {
        let m = String(method || "GET").toUpperCase();
        const p = fold(urlPath);
        if (p === "/graphql") m = "GRAPHQL";
        const fields = [
          new Date().toISOString().replace(/\.\d+Z$/, "Z"),
          process.env.GITHUB_WORKFLOW || "", process.env.GITHUB_JOB || "",
          get("x-ratelimit-resource"), get("x-ratelimit-used"), get("x-ratelimit-remaining"), get("x-ratelimit-reset"),
          `${m} ${p} ${status} [${via}:${script} tok=${tok}]`,
        ];
        write(["gh-call", ...fields.map(clean)].join("\t") + "\n");
      } catch {}
    };

    // fetch (Node 18+, Bun, and every client built on them: octokit, @actions/github on undici).
    const origFetch = globalThis.fetch;
    if (typeof origFetch === "function") {
      const wrapped = function fetch(input, init) {
        let noted = null;
        try {
          const href = typeof input === "string" ? input : input instanceof URL ? input.href : input && input.url;
          const u = new URL(String(href));
          if (HOSTS.has(u.hostname)) {
            const method = (init && init.method) || (input && typeof input === "object" && input.method) || "GET";
            let auth = "";
            const h = (init && init.headers) || (input && typeof input === "object" && input.headers);
            if (h) {
              if (typeof h.get === "function") auth = h.get("authorization") || "";
              else if (Array.isArray(h)) auth = (h.find((e) => String(e[0]).toLowerCase() === "authorization") || [])[1] || "";
              else for (const k of Object.keys(h)) if (k.toLowerCase() === "authorization") auth = h[k];
            }
            noted = { method, path: u.pathname, tok: auth ? fingerprint(auth) : "none" };
          }
        } catch {}
        const result = origFetch.apply(this, arguments);
        if (noted) {
          try {
            result.then(
              (r) => { try { log(noted.method, noted.path, r.status, (n) => r.headers.get(n), noted.tok, runtime + "-fetch"); } catch {} },
              () => {},
            );
          } catch {}
        }
        return result;
      };
      try {
        Object.defineProperty(globalThis, "fetch", { value: wrapped, writable: true, configurable: true, enumerable: true });
      } catch {}
    }

    // node:https (Node's own clients: @actions/http-client, older octokit, got, axios). Bun's node:https is its own
    // code, not globalThis.fetch, so wrapping both logs each request once.
    const https = require("https");
    const wrap = (orig) =>
      function (...args) {
        const req = orig.apply(this, args);
        try {
          const host = String(req.host || (req.getHeader && req.getHeader("host")) || "").split(":")[0];
          if (HOSTS.has(host)) {
            const method = req.method;
            const reqPath = req.path;
            req.once("response", (res) => {
              try {
                // Read at the response: a client may set the header after https.request returns.
                let tok = "?";
                try { const a = req.getHeader("authorization"); tok = a ? fingerprint(a) : "none"; } catch {}
                log(method, reqPath, res.statusCode, (n) => res.headers[n], tok, runtime + "-https");
              } catch {}
            });
          }
        } catch {}
        return req;
      };
    if (!https.__apiCallLogWrapped) {
      https.request = wrap(https.request);
      https.get = function (...args) {
        const req = https.request(...args);
        req.end();
        return req;
      };
      https.__apiCallLogWrapped = true;
      // ESM `import { request } from "node:https"` reads the patched functions too.
      try { require("module").syncBuiltinESMExports(); } catch {}
    }
  } catch {}
})();
