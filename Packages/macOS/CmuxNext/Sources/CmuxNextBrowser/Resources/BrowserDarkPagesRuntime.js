// Dark Pages runtime (isolated script world): checks whether a web page already has a dark look
// of its own and enables or disables the bundled Dark Reader engine (globalThis.__cmuxDarkEngine)
// without reloading the document or leaking globals into the page's world.
(() => {
  if (globalThis.__cmuxDarkPages) return;

  let running = false;
  let activeThemeKey = "";
  let proxyGuardInstalled = false;

  const isWebHTML = () => {
    const scheme = globalThis.location && globalThis.location.protocol;
    if (scheme !== "http:" && scheme !== "https:") return false;
    const type = (globalThis.document && globalThis.document.contentType) || "";
    return type === "text/html" || type === "application/xhtml+xml";
  };

  // Dark Reader tries to inject an inline <script class="darkreader darkreader--proxy"> into the
  // page's <head>. Under Trusted Types (`require-trusted-types-for 'script'`) that throws TypeError,
  // and under strict CSP it triggers violation reports. Drop only that script insertion inside our
  // isolated world so Dark Reader runs cleanly everywhere without touching the page's CSP/TT surface.
  const installProxyGuard = () => {
    if (proxyGuardInstalled) return;
    proxyGuardInstalled = true;
    const isProxyScript = (node) =>
      Boolean(node && node.nodeName === "SCRIPT" && node.classList && node.classList.contains("darkreader--proxy"));

    if (typeof Node !== "undefined" && Node.prototype) {
      const origInsertBefore = Node.prototype.insertBefore;
      if (typeof origInsertBefore === "function") {
        Node.prototype.insertBefore = function (node, before) {
          if (isProxyScript(node)) return node;
          return origInsertBefore.call(this, node, before);
        };
      }
      const origAppendChild = Node.prototype.appendChild;
      if (typeof origAppendChild === "function") {
        Node.prototype.appendChild = function (node) {
          if (isProxyScript(node)) return node;
          return origAppendChild.call(this, node);
        };
      }
    }
    if (typeof Element !== "undefined" && Element.prototype && typeof Element.prototype.append === "function") {
      const origAppend = Element.prototype.append;
      Element.prototype.append = function (...nodes) {
        if (isProxyScript(this)) return;
        const filtered = nodes.filter((n) => !isProxyScript(n));
        if (filtered.length !== nodes.length && filtered.length === 0) return;
        return origAppend.apply(this, filtered);
      };
    }
  };

  const ensureEngine = () => {
    if (globalThis.DarkReader) return true;
    const start = globalThis.__cmuxDarkEngine;
    if (typeof start !== "function") return false;
    installProxyGuard();
    start.call(globalThis);
    if (!globalThis.DarkReader) return false;
    if (typeof globalThis.DarkReader.setFetchMethod === "function" && typeof globalThis.fetch === "function") {
      globalThis.DarkReader.setFetchMethod(globalThis.fetch.bind(globalThis));
    }
    return true;
  };

  const rgba = (text) => {
    const s = text || "";
    const m = /^rgba?\(\s*([\d.]+)[\s,]+([\d.]+)[\s,]+([\d.]+)(?:\s*[,/]\s*([\d.]+)(%?))?\s*\)$/.exec(s);
    if (m) {
      const alpha = m[4] === undefined ? 1 : parseFloat(m[4]) / (m[5] ? 100 : 1);
      return [+m[1], +m[2], +m[3], alpha];
    }
    // CSS Color 4: color(srgb r g b [/ a]) and color(display-p3 r g b [/ a]).
    const num = "([+-]?(?:\\d+\\.?\\d*|\\.\\d+)(?:e[+-]?\\d+)?)";
    const c4 = new RegExp(`^color\\(\\s*(?:srgb|display-p3)\\s+${num}\\s+${num}\\s+${num}(?:\\s*\\/\\s*${num}(%?))?\\s*\\)$`, "i").exec(s);
    if (c4) {
      const alpha = c4[4] === undefined ? 1 : parseFloat(c4[4]) / (c4[5] ? 100 : 1);
      return [Math.max(0, Math.min(1, +c4[1])) * 255, Math.max(0, Math.min(1, +c4[2])) * 255, Math.max(0, Math.min(1, +c4[3])) * 255, alpha];
    }
    return null;
  };

  const luminance = (color) => (0.2126 * color[0] + 0.7152 * color[1] + 0.0722 * color[2]) / 255;

  const groundLuminance = (element) => {
    if (!element || typeof globalThis.getComputedStyle !== "function") return null;
    const color = rgba(globalThis.getComputedStyle(element).backgroundColor);
    return color && color[3] >= 0.5 ? luminance(color) : null;
  };

  // Reads the site's own background in one synchronous task with our darkreader styles disabled,
  // so the page never flashes while checking whether it already ships a dark theme.
  const siteIsDark = () => {
    const doc = globalThis.document;
    const root = doc && doc.documentElement;
    if (!root) return false;
    if (doc.querySelector('meta[name="darkreader-lock"]')) return true;
    if (root.hasAttribute("data-darkreader-mode") && !running) return true;

    const ours = Array.from(doc.querySelectorAll("style.darkreader, link.darkreader")).filter((sheet) => !sheet.disabled);
    const adopted = Array.from(doc.adoptedStyleSheets || []).filter((sheet) => {
      try {
        return !sheet.disabled && sheet.cssRules[0] && sheet.cssRules[0].selectorText === "#__darkreader__adoptedOverride";
      } catch {
        return false;
      }
    });
    for (const sheet of ours) sheet.disabled = true;
    for (const sheet of adopted) sheet.disabled = true;
    try {
      let seen = groundLuminance(doc.body);
      if (seen == null) seen = groundLuminance(root);
      if (seen == null && globalThis.innerWidth > 0 && globalThis.innerHeight > 0 && typeof doc.elementsFromPoint === "function") {
        const votes = [];
        for (const [rx, ry] of [
          [0.5, 0.5],
          [0.25, 0.3],
          [0.75, 0.7],
        ]) {
          for (const element of doc.elementsFromPoint(globalThis.innerWidth * rx, globalThis.innerHeight * ry)) {
            const value = groundLuminance(element);
            if (value != null) {
              votes.push(value);
              break;
            }
          }
        }
        if (votes.length) {
          votes.sort((a, b) => a - b);
          seen = votes[Math.floor(votes.length / 2)];
        }
      }
      if (seen != null) return seen < 0.5;
      const meta = doc.querySelector('meta[name="color-scheme" i]');
      const asked = ((globalThis.getComputedStyle && globalThis.getComputedStyle(root).colorScheme) || "") + " " + ((meta && meta.content) || "");
      const darkMedia = typeof globalThis.matchMedia === "function" && globalThis.matchMedia("(prefers-color-scheme: dark)").matches;
      return /\bdark\b/i.test(asked) && darkMedia;
    } finally {
      for (const sheet of ours) sheet.disabled = false;
      for (const sheet of adopted) sheet.disabled = false;
    }
  };

  const disable = () => {
    if (running && globalThis.DarkReader) {
      try {
        globalThis.DarkReader.disable();
      } catch {
        // Already disabled or detached.
      }
    }
    running = false;
    activeThemeKey = "";
    const doc = globalThis.document;
    return doc && typeof doc.querySelector === "function" && doc.querySelector('meta[name="darkreader-lock"]') ? "own" : "off";
  };

  const enable = (theme) => {
    const doc = globalThis.document;
    if (!doc || !doc.documentElement) return "off";
    if (doc.querySelector('meta[name="darkreader-lock"]')) {
      disable();
      return "own";
    }
    const nextKey = JSON.stringify(theme || {});
    if (running && activeThemeKey === nextKey) return "on";
    try {
      if (!ensureEngine()) return "off";
      globalThis.DarkReader.enable(theme);
      running = true;
      activeThemeKey = nextKey;
      return "on";
    } catch {
      disable();
      return "off";
    }
  };

  globalThis.__cmuxDarkPages = {
    apply(mode, theme) {
      if (!isWebHTML()) return disable();
      if (mode === "off") return disable();
      if (mode === "auto") {
        if (siteIsDark()) {
          disable();
          return "own";
        }
        return enable(theme);
      }
      if (mode === "on") return enable(theme);
      return disable();
    },
    disable,
    siteIsDark,
    state() {
      return running ? "on" : "off";
    },
  };
})();
