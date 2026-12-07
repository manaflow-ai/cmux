(() => {
  "use strict";

  if (globalThis.__cmuxDesignMode) return;

  const handler = globalThis.webkit?.messageHandlers?.cmuxDesignMode;
  const styleProperties = new Set([
    "width", "height",
    "margin-top", "margin-right", "margin-bottom", "margin-left",
    "padding-top", "padding-right", "padding-bottom", "padding-left",
    "font-family", "font-size", "font-weight", "line-height",
    "color", "background-color", "border-color", "border-radius",
  ]);
  const capturedStyleProperties = [
    "display", "position", "box-sizing", "width", "height",
    "margin-top", "margin-right", "margin-bottom", "margin-left",
    "padding-top", "padding-right", "padding-bottom", "padding-left",
    "font-family", "font-size", "font-weight", "line-height",
    "color", "background-color", "border-color", "border-width", "border-radius",
  ];
  const preferredAttributes = ["data-testid", "data-test", "data-qa", "aria-label", "name"];
  const selectorAttributes = new Set(["id", "class", ...preferredAttributes]);
  const urlBearingAttributes = new Set([
    "action", "cite", "data", "formaction", "href", "ping", "poster", "src", "srcset",
  ]);
  const maxSnapshotCharacters = 128 * 1024;
  const maxTextCharacters = 16 * 1024;
  const maxTextNodeCount = 512;
  const maxSelectorCharacters = 2048;
  const maxSelectorValueCharacters = 160;
  const maxStyleValueCharacters = 512;
  const maxSnippetCharacters = 2400;
  const maxSnippetNodes = 512;
  const maxSelectionRecoveryAttempts = 8;
  const maxAnnotationReferences = 8;
  // The elements one region selects at most (a box over a whole page holds a few big containers).
  const maxRegionElements = 24;
  const mutationEmissionInterval = 100;
  const redactedValue = "<redacted>";
  const sensitiveNamePattern = /(?:^|[-_:])(api[-_]?key|auth|authorization|credential|csrf|password|passwd|secret|session|token)(?:$|[-_:])/i;
  const sensitiveAutocompletePattern = /(?:current-password|new-password|one-time-code|cc-number|cc-csc)/i;
  const voidElements = new Set(["area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr"]);

  let enabled = false;
  let revision = 0;
  let selectedElement = null;
  let selectedBaseline = null;
  let selectedIdentity = null;
  let activeReference = null;
  let hoveredElement = null;
  let hoveredSelectionIndex = null;
  let overlayHost = null;
  let overlay = null;
  let observer = null;
  let refreshScheduled = false;
  let selectionIdentityNeedsRefresh = false;
  let selectionRecoveryFrame = 0;
  let selectionRecoveryAttemptsRemaining = 0;
  let editStateNeedsEmit = false;
  let overlayFrame = 0;
  let captureHidden = false;
  // Measure (BrowserMeasureScript) is over the page: design mode's outlines, pins, dock and keys stand aside.
  let measuring = false;
  let captureSelectionValid = true;
  let mutationEmissionFrame = 0;
  let lastMutationEmissionAt = 0;
  let lastMutationEmissionSignature = "";
  const edits = new Map();
  const styleOriginals = new Map();
  const textOriginals = new Map();
  const selectedReferences = [];
  // Each selection gets a stable palette color by position, shared between
  // its page outline and its composer pill so users can match them.
  // Annotate Page is one blue (Lucas, 2026-12-04: "use blue colour pen"): hover, picks, regions and ink.
  const selectionPalette = ["#0A84FF"];
  const selectionColor = (index) => selectionPalette[((index % selectionPalette.length) + selectionPalette.length) % selectionPalette.length];
  // Colors stick to a selection for its lifetime (assigned at pick time);
  // removals must not recolor the surviving pills/outlines.
  let colorSequence = 0;
  // The color the NEXT pick will take; hover/marquee targeting previews it so
  // the target is already tinted like the pill and outline it will become.
  const upcomingColor = () => selectionColor(colorSequence);
  const colorChannels = (hex) => [
    parseInt(hex.slice(1, 3), 16),
    parseInt(hex.slice(3, 5), 16),
    parseInt(hex.slice(5, 7), 16),
  ];
  const colorWithAlpha = (hex, alpha) => {
    const [r, g, b] = colorChannels(hex);
    return `rgba(${r}, ${g}, ${b}, ${alpha})`;
  };
  // Legible badge text on both dark (blue/purple) and bright (yellow) tints.
  const contrastingTextColor = (hex) => {
    const [r, g, b] = colorChannels(hex);
    return (0.299 * r + 0.587 * g + 0.114 * b) / 255 > 0.62 ? "rgba(0, 0, 0, 0.88)" : "white";
  };

  // Captured annotation regions: one immutable context artifact per stroke.
  const regionReferences = [];
  const marqueeThresholdPixels = 5;
  let pendingPointer = null;
  let marqueeActive = false;
  let marqueePoints = [];
  let annotationSequence = 0;
  let pendingAnnotation = null;
  let annotationPhase = "idle";
  let suppressClicksUntil = 0;
  // Exclusive interaction modes: "select" picks elements, "draw" captures
  // freehand regions. Never both at once.
  // The dock's mode: `select` (click an element; drag a region), `region` (drag a box), `draw`
  // (a freehand stroke) or `erase` (click a pick to take it away). It stays until the next choice.
  let interactionMode = "select";
  const interactionModes = ["select", "region", "draw", "erase"];
  // The right-click menu's element, while the menu is open.
  let menuTarget = null;
  // A short word on the hover badge ("Copied") until `badgeFlashUntil`.
  let badgeFlash = null;
  let badgeFlashUntil = 0;

  // Comments (cmux-next; David Beyer 2026-11-20: "I like the way Codex does it ... if I wanna do a
  // lot of them, this would be visually messy"). A click opens one small comment bubble under the
  // element, with no buttons: Return adds the pick with its comment, Shift-Return is a new line,
  // Escape drops it. An added pick keeps a numbered pin; clicking it again edits its comment, and
  // Delete on an emptied comment removes it. Only added picks are in snapshots, so the chat gets
  // one card per pick, once, with its comment.
  const maxCommentCharacters = 2000;
  // The bubble's words, in the app's language (`configure`); English until then.
  let strings = {
    placeholder: "Add a comment", add: "Return to add", save: "Return to save",
    send: "Command-Return to send to agent", sending: "Sending…", sent: "Sent", answered: "Agent replied",
    failed: "Not answered", resolve: "Resolve", addButton: "Add", delete: "Delete", cancel: "Cancel",
    saveButton: "Save", select: "Select", region: "Region", draw: "Draw", erase: "Erase", measure: "Measure", done: "Done",
    comment: "Comment", copy: "Copy", copyHTML: "Copy HTML", copySelector: "Copy Selector",
    selectParent: "Select Parent", copied: "Copied", picture: "Copy Picture", sendButton: "Send", sendTo: "Send to", move: "Move",
  };
  // The number each pick's marker shows, by its selector: its number in the agent chat's annotations
  // (`setPinNumbers`), so a marker and the chat's chip agree. A pick the chat has not echoed yet
  // shows its place among the page's picks.
  let pinNumbers = new Map();
  // Comment threads (diff-comments-threads-v1): when the workspace's agent chat keeps them, Command-Return
  // in a bubble adds the pick and asks the app to send it to the agent at once
  // (`send_requested`), and the pick's thread card next to its pin shows "Sent", then the agent's
  // reply, with Resolve (`thread_resolve`). Both are posted only for a real key or click. Off, the
  // pick goes to the chat composer as a chip, as before.
  let sendAvailable = false;
  // Send (Lucas, 2026-12-06: "we'll have a send button, which is Cmd Enter as a shortcut to send, and
  // we'll also have a caret which allows us to decide where to send it to"): picks wait on the page
  // until Send, then all go to one target. The app gives the targets (`setSendTargets`): the chat its
  // routing picks (`sendDefault`), each visible chat and terminal of the workspace, and Chief.
  // `sendTarget` is the one picked from the caret's menu, until design mode ends.
  let sendTargets = [];
  let sendDefault = null;
  let sendTarget = null;
  // The target menu's highlighted row (keyboard or pointer), -1 for none.
  let targetActive = -1;
  // A target list that came while the menu was open: applied when it closes, so no row moves under the
  // pointer (Lucas, 2026-12-06: "sometimes there's also a jitter when opening it").
  let pendingTargets = null;
  // The dock's count in words (`configure`): `{sample: "{n} annotation(s)"}` per plural sample, read by
  // the language's plural rule; English until then.
  let countForms = null;
  let countLocale = null;
  const countLabel = (count) => {
    if (countForms) {
      try {
        const rules = new Intl.PluralRules(countLocale || undefined);
        const kind = rules.select(count);
        const sample = Object.keys(countForms).find((key) => rules.select(Number(key)) === kind);
        if (sample) return countForms[sample].replace("{n}", String(count));
      } catch (_) {}
    }
    return `${count} ${count === 1 ? "annotation" : "annotations"}`;
  };
  // Asks the app for the targets at most once a second (the pointer coming to the dock asks too).
  let targetsAskedAt = 0;
  const askTargets = () => {
    const now = Date.now();
    if (now - targetsAskedAt < 1000) return;
    targetsAskedAt = now;
    try { handler?.postMessage({ type: "send_targets_requested" }); } catch (_) {}
  };
  // The dock where it was dragged (`{x, y}`, its top-left corner in the viewport), null for its home.
  let dockPosition = null;
  const maxReplyCharacters = 8000;
  // The pick whose bubble is open: `{ reference, isNew }`, or null.
  let draft = null;
  // The native composer card's viewport rect. The webview's tracking area
  // still receives mouse moves over the card (tracking ignores z-order), so
  // the runtime must treat that region as hover-dead itself.
  let composerFrame = null;
  // What the page world read about an element (React's fiber is invisible from this world): asked
  // per element through `cmux-annotate-probe` (BrowserDesignModeScript.pageProbe), kept per element.
  const pageContext = new WeakMap();
  // The elements ↑ walked up from, the first one the pointer's own: the hover stays on the walked-up
  // element while the pointer stays inside that first one.
  let hoverTrail = [];

  const number = (value) => {
    const parsed = Number.parseFloat(String(value || "0"));
    return Number.isFinite(parsed) ? parsed : 0;
  };

  const bounded = (value, limit) => {
    const string = String(value ?? "");
    if (string.length <= limit) return string;
    return `${string.slice(0, Math.max(0, limit - 1))}…`;
  };

  const hasSensitiveName = (value) => sensitiveNamePattern.test(
    String(value || "").replace(/([a-z0-9])([A-Z])/g, "$1-$2"),
  );

  const cssEscape = (value) => {
    if (globalThis.CSS && typeof globalThis.CSS.escape === "function") {
      return globalThis.CSS.escape(String(value));
    }
    return String(value).replace(/[^a-zA-Z0-9_-]/g, (character) => `\\${character}`);
  };

  const attributeValue = (value) => String(value)
    .replace(/\\/g, "\\\\")
    .replace(/"/g, "\\\"")
    .replace(/\n/g, "\\a ")
    .replace(/\r/g, "");

  const isUniqueFor = (selector, element) => {
    if (!selector || selector.length > maxSelectorCharacters) return false;
    try {
      const matches = document.querySelectorAll(selector);
      return matches.length === 1 && matches[0] === element;
    } catch (_) {
      return false;
    }
  };

  const classSelector = (element) => {
    const classes = [];
    for (const value of element.classList || []) {
      if (value.length > 0 && value.length <= 48
          && !/^(active|selected|hover|focus|open|closed|disabled)$/i.test(value)) {
        classes.push(value);
        if (classes.length === 3) break;
      }
    }
    if (!classes.length) return "";
    return `${element.localName}${classes.map((value) => `.${cssEscape(value)}`).join("")}`;
  };

  const structuralSelector = (element) => {
    const parts = [];
    let current = element;
    while (current && current.nodeType === 1 && parts.length < 7) {
      let part = current.localName || "*";
      if (current.id && current.id.length <= maxSelectorValueCharacters) {
        part = `#${cssEscape(current.id)}`;
        parts.unshift(part);
        break;
      }
      const stableClass = classSelector(current);
      if (stableClass) part = stableClass;
      const parent = current.parentElement;
      if (parent) {
        let matchingSiblingCount = 0;
        let matchingIndex = 0;
        for (const sibling of parent.children) {
          if (sibling.localName !== current.localName) continue;
          matchingSiblingCount += 1;
          if (sibling === current) matchingIndex = matchingSiblingCount;
        }
        if (matchingSiblingCount > 1) part += `:nth-of-type(${matchingIndex})`;
      }
      parts.unshift(part);
      const candidate = parts.join(" > ");
      if (isUniqueFor(candidate, element)) return candidate;
      current = parent;
    }
    return parts.join(" > ");
  };

  // Absolute XPath (id-anchored when possible), the primary human-facing
  // element identity in badges, chips, and the copied payload.
  //
  // An id anchors the path only when it is plainly literal-safe (no quotes or
  // exotic characters), non-sensitive, and unique in the document; anything
  // else falls back to the positional path so badges and payloads never carry
  // user-bearing or ambiguous identifiers.
  const xpathAnchorId = (node) => {
    const id = node.id;
    if (!id || id.length > 64) return null;
    if (!/^[A-Za-z0-9._:-]+$/.test(id)) return null;
    if (hasSensitiveName(id)) return null;
    try {
      if (document.querySelectorAll(`[id="${cssEscape(id)}"]`).length !== 1) return null;
    } catch (_) {
      return null;
    }
    return id;
  };

  const xpathFor = (element) => {
    const parts = [];
    let current = element;
    while (current && current.nodeType === 1) {
      const anchor = xpathAnchorId(current);
      if (anchor) {
        parts.unshift(`//*[@id="${anchor}"]`);
        return parts.join("/");
      }
      let index = 1;
      let sibling = current.previousElementSibling;
      while (sibling) {
        if (sibling.localName === current.localName) index += 1;
        sibling = sibling.previousElementSibling;
      }
      parts.unshift(`${current.localName || "*"}[${index}]`);
      current = current.parentElement;
    }
    return `/${parts.join("/")}`;
  };

  const truncateMiddle = (value, max = 64) => (
    value.length <= max
      ? value
      : `${value.slice(0, Math.ceil(max / 2) - 1)}…${value.slice(-Math.floor(max / 2))}`
  );

  // Guaranteed-unique fallback: an nth-child path from the nearest #id
  // ancestor (or the root) down to the element. Unlike structuralSelector's
  // bounded walk, this always resolves to exactly one element, so deeply
  // nested elements with repeated class patterns stay selectable.
  const pathSelector = (element) => {
    const parts = [];
    let current = element;
    while (current && current.nodeType === 1) {
      if (current.id && current.id.length <= maxSelectorValueCharacters) {
        parts.unshift(`#${cssEscape(current.id)}`);
        break;
      }
      const parent = current.parentElement;
      if (!parent) {
        parts.unshift(current.localName || "*");
        break;
      }
      const index = Array.prototype.indexOf.call(parent.children, current) + 1;
      parts.unshift(`${current.localName || "*"}:nth-child(${index})`);
      current = parent;
    }
    return parts.join(" > ");
  };

  const selectorsFor = (element) => {
    // Redaction boundary: every form control is classified sensitive, and
    // selection recovery depends on unique selectors, so developer-assigned
    // identifiers (id, name, data-testid) stay usable as selector sources.
    // User-bearing content (values, text, accessibility labels) is redacted.
    const candidates = [];
    if (element.id && element.id.length <= maxSelectorValueCharacters) {
      candidates.push(`#${cssEscape(element.id)}`);
    }
    const sensitive = isSensitiveElement(element);
    for (const name of preferredAttributes) {
      // Accessibility labels on sensitive controls can embed user
      // identifiers; never derive selectors from them.
      if (sensitive && name === "aria-label") continue;
      const value = element.getAttribute?.(name);
      if (!value || value.length > 160) continue;
      candidates.push(`${element.localName}[${name}="${attributeValue(value)}"]`);
      candidates.push(`[${name}="${attributeValue(value)}"]`);
    }
    const classes = classSelector(element);
    if (classes) candidates.push(classes);
    candidates.push(structuralSelector(element));
    candidates.push(pathSelector(element));

    const unique = [];
    for (const candidate of candidates) {
      if (!candidate || unique.includes(candidate)) continue;
      if (isUniqueFor(candidate, element)) unique.push(candidate);
      if (unique.length === 6) break;
    }
    return unique;
  };

  const isSensitiveElement = (element) => {
    if (!element || element.nodeType !== 1) return false;
    if (["script", "style"].includes(element.localName)) return true;
    if (element instanceof HTMLInputElement || element instanceof HTMLTextAreaElement
        || ["select", "option", "optgroup"].includes(element.localName)) return true;
    let editableAncestor = element;
    while (editableAncestor) {
      const contentEditable = String(editableAncestor.getAttribute?.("contenteditable") || "").toLowerCase();
      const role = String(editableAncestor.getAttribute?.("role") || "").toLowerCase();
      if (editableAncestor.isContentEditable
          || (editableAncestor.hasAttribute?.("contenteditable") && contentEditable !== "false")
          || ["textbox", "combobox", "listbox"].includes(role)) return true;
      editableAncestor = editableAncestor.parentElement;
    }
    const autocomplete = String(element.getAttribute?.("autocomplete") || "");
    if (sensitiveAutocompletePattern.test(autocomplete)) return true;
    return hasSensitiveName(element.getAttribute?.("name")) || hasSensitiveName(element.id);
  };

  const sanitizedAttributeValue = (element, attribute) => {
    const name = String(attribute.name || "");
    const value = String(attribute.value || "");
    if (urlBearingAttributes.has(name.toLowerCase())
        || hasSensitiveName(name)
        || (isSensitiveElement(element)
          && !["id", "name", "type", "autocomplete", "class", "role"].includes(name.toLowerCase()))
        || /(?:token|secret|password|passwd|credential|authorization|api[-_]?key)\s*[:=]/i.test(value)) {
      return redactedValue;
    }
    return value;
  };

  const hasSensitiveAncestor = (node, root) => {
    let current = node.parentElement;
    while (current) {
      if (isSensitiveElement(current)) return true;
      if (current === root) return false;
      current = current.parentElement;
    }
    return false;
  };

  const boundedTextValue = (element) => {
    if (isSensitiveElement(element)) return redactedValue;
    const parts = [];
    let remaining = maxTextCharacters;
    let visited = 0;
    const walker = document.createTreeWalker(element, 4);
    while (remaining > 0 && visited < maxTextNodeCount) {
      const node = walker.nextNode();
      if (!node) break;
      visited += 1;
      if (hasSensitiveAncestor(node, element)) continue;
      const value = bounded(node.nodeValue, remaining);
      parts.push(value);
      remaining -= value.length;
    }
    return parts.join("");
  };

  const textIsEditable = (element) => {
    if (isSensitiveElement(element)) return false;
    if (element.childElementCount !== 0
        || ["html", "body", "script", "style"].includes(element.localName)) return false;
    let length = 0;
    let visited = 0;
    for (const node of element.childNodes || []) {
      visited += 1;
      if (visited > maxTextNodeCount) return false;
      if (node.nodeType !== 3) continue;
      length += node.nodeValue?.length || 0;
      if (length > maxTextCharacters) return false;
    }
    return true;
  };

  const identityFor = (element) => {
    const childTags = [];
    for (const child of element.children || []) {
      childTags.push(child.localName || "");
      if (childTags.length === 16) break;
    }
    const stableAttributes = [];
    let visitedAttributes = 0;
    for (const attribute of element.attributes || []) {
      visitedAttributes += 1;
      if (visitedAttributes > 64) break;
      const name = String(attribute.name || "").toLowerCase();
      if (["class", "style"].includes(name) || urlBearingAttributes.has(name) || hasSensitiveName(name)) continue;
      stableAttributes.push(`${bounded(name, maxSelectorValueCharacters)}=${bounded(attribute.value, maxSelectorValueCharacters)}`);
      if (stableAttributes.length === 16) break;
    }
    stableAttributes.sort();
    const parent = element.parentElement;
    return [
      element.namespaceURI || "",
      element.localName || "",
      bounded(element.getAttribute?.("role"), maxSelectorValueCharacters),
      bounded(element.getAttribute?.("type"), maxSelectorValueCharacters),
      JSON.stringify(stableAttributes),
      String(element.childElementCount || 0),
      childTags.join(","),
      parent?.namespaceURI || "",
      parent?.localName || "",
      bounded(parent?.id, maxSelectorValueCharacters),
      bounded(parent?.getAttribute?.("role"), maxSelectorValueCharacters),
    ].join("|");
  };

  const escapedMarkup = (value) => String(value)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;");

  const boundedSnippet = (element) => {
    const parts = [];
    let remaining = maxSnippetCharacters;
    let visited = 0;
    let traversalExhausted = false;
    const append = (value) => {
      if (remaining <= 0) return;
      const string = String(value);
      if (string.length <= remaining) {
        parts.push(string);
        remaining -= string.length;
      } else {
        parts.push(remaining === 1 ? "…" : `${string.slice(0, remaining - 1)}…`);
        remaining = 0;
      }
    };
    const visit = (node, depth) => {
      if (remaining <= 0 || traversalExhausted) return;
      if (visited >= maxSnippetNodes) {
        traversalExhausted = true;
        append("…");
        return;
      }
      visited += 1;
      if (node.nodeType === 3) {
        append(escapedMarkup(bounded(node.nodeValue, Math.min(remaining, maxTextCharacters))));
        return;
      }
      if (node.nodeType !== 1) return;
      const tag = node.localName || "element";
      append(`<${tag}`);
      for (const attribute of node.attributes || []) {
        if (remaining <= 0) break;
        const value = escapedMarkup(bounded(sanitizedAttributeValue(node, attribute), Math.min(remaining, 512)));
        append(` ${attribute.name}="${value}"`);
      }
      append(">");
      if (voidElements.has(tag)) return;
      if (isSensitiveElement(node)) {
        append(redactedValue);
      } else if (depth < 5) {
        for (const child of node.childNodes || []) {
          visit(child, depth + 1);
          if (traversalExhausted) break;
        }
      } else if (node.childNodes?.length) {
        append("…");
      }
      append(`</${tag}>`);
    };
    visit(element, 0);
    return parts.join("");
  };

  const computedStylesFor = (element) => {
    const computed = getComputedStyle(element);
    const result = {};
    for (const property of capturedStyleProperties) {
      result[property] = bounded(computed.getPropertyValue(property).trim(), maxStyleValueCharacters);
    }
    return result;
  };

  const canonicalStyleValue = (property, value) => {
    const style = document.createElement("span").style;
    style.setProperty(property, value, "important");
    const canonical = style.getPropertyValue(property);
    return canonical && style.getPropertyPriority(property) === "important"
      ? bounded(canonical, maxStyleValueCharacters)
      : null;
  };

  const rectFor = (element) => {
    const rect = element.getBoundingClientRect();
    return { x: rect.x, y: rect.y, width: rect.width, height: rect.height };
  };

  // Shipped React 19 bundles do not retain the old Fiber source hint. cmux
  // webviews can opt in at component boundaries with bounded metadata instead;
  // arbitrary pages still get the dev-only Fiber hint below when present.
  const explicitMetadataFor = (element) => {
    let node = element;
    let hops = 0;
    while (node && hops < 8) {
      const source = node.getAttribute?.("data-cmux-source");
      const component = node.getAttribute?.("data-cmux-component");
      if (source || component) {
        const match = typeof source === "string" && source.match(/^(.*):(\d+)(?::(\d+))?$/);
        return {
          component: typeof component === "string" && component.length > 0 ? component : null,
          sourceLocation: match
            ? { file: bounded(match[1], 512), line: Number(match[2]), column: match[3] ? Number(match[3]) : null }
            : null,
        };
      }
      node = node.parentElement;
      hops += 1;
    }
    return null;
  };

  // React component identity from the fiber tree (Cursor-style): nearest
  // named components up the owner chain plus the nearest component's prop
  // KEYS. Prop values are never captured — they can carry user data.
  const reactContextFor = (element) => {
    try {
      let node = element;
      let hops = 0;
      while (node && hops < 8) {
        const fiberKey = Object.keys(node).find((key) => key.startsWith("__reactFiber$"));
        if (fiberKey) {
          const components = [];
          let propKeys = null;
          let sourceLocation = null;
          let fiber = node[fiberKey];
          let steps = 0;
          while (fiber && components.length < 4 && steps < 64) {
            const type = fiber.type;
            const name = typeof type === "function"
              ? (type.displayName || type.name)
              : (type && typeof type === "object" ? (type.displayName || type.render?.displayName || type.render?.name) : null);
            if (name && name.length > 1) {
              components.push(name);
              if (!propKeys && fiber.memoizedProps && typeof fiber.memoizedProps === "object") {
                propKeys = Object.keys(fiber.memoizedProps).filter((key) => key !== "children").slice(0, 12);
              }
            }
            // React dev builds retain this source hint. Production builds do
            // not, so absence is represented by omission rather than a guess.
            if (!sourceLocation && fiber._debugSource && typeof fiber._debugSource === "object") {
              const source = fiber._debugSource;
              if (typeof source.fileName === "string" && Number.isFinite(source.lineNumber)) {
                sourceLocation = {
                  file: source.fileName,
                  line: Number(source.lineNumber),
                  column: Number.isFinite(source.columnNumber) ? Number(source.columnNumber) : null,
                };
              }
            }
            fiber = fiber.return;
            steps += 1;
          }
          if (components.length || sourceLocation) return { components, propKeys: propKeys || [], sourceLocation };
          return null;
        }
        node = node.parentElement;
        hops += 1;
      }
    } catch (_) {}
    return null;
  };

  // The page's own words, bounded: `{components, file, line}` from the probe.
  const boundedPageContext = (value) => {
    if (!value || typeof value !== "object") return null;
    const components = (Array.isArray(value.components) ? value.components : [])
      .filter((name) => typeof name === "string" && name.length > 0)
      .slice(0, 4)
      .map((name) => bounded(name, 160));
    const line = Number(value.line);
    const sourceLocation = typeof value.file === "string" && value.file && Number.isInteger(line) && line > 0
      ? { file: bounded(value.file, 512), line, column: null }
      : null;
    return components.length || sourceLocation ? { components, sourceLocation } : null;
  };

  // Asks the page world's probe about `element`: it answers synchronously in the element's
  // `data-cmux-annotate` attribute, which this world reads and takes away. Nil without a probe
  // (not a React page, or a page that answers nothing).
  const pageContextFor = (element) => {
    if (!element || element.nodeType !== 1) return null;
    if (pageContext.has(element)) return pageContext.get(element);
    let value = null;
    try {
      element.removeAttribute("data-cmux-annotate");
      element.dispatchEvent(new CustomEvent("cmux-annotate-probe"));
      const raw = element.getAttribute("data-cmux-annotate");
      element.removeAttribute("data-cmux-annotate");
      value = boundedPageContext(raw ? JSON.parse(raw) : null);
    } catch (_) {}
    pageContext.set(element, value);
    return value;
  };

  const baselineFor = (element) => {
    const selectors = selectorsFor(element);
    if (!selectors.length) return null;
    const react = reactContextFor(element);
    const explicit = explicitMetadataFor(element);
    // What the page world read, where React's fiber is (this world cannot see it).
    const grab = pageContextFor(element);
    const components = react?.components?.length ? react.components : [...(grab?.components || [])];
    if (explicit?.component && !components.includes(explicit.component)) components.unshift(explicit.component);
    return {
      selector: selectors[0],
      selectors,
      xpath: xpathFor(element),
      tag_name: element.localName || "element",
      dom_snippet: boundedSnippet(element),
      text_content: boundedTextValue(element),
      text_editable: textIsEditable(element),
      computed_styles: computedStylesFor(element),
      react_components: components,
      react_prop_keys: react?.propKeys || [],
      source_location: explicit?.sourceLocation || grab?.sourceLocation || react?.sourceLocation || null,
    };
  };

  const rebaseEdits = (baseline) => {
    for (const [id, edit] of edits) {
      if (edit.kind === "style") {
        edits.set(id, {
          ...edit,
          original_value: baseline.computed_styles?.[edit.property] || "",
        });
      } else if (edit.kind === "text" && baseline.text_editable) {
        edits.set(id, { ...edit, original_value: baseline.text_content });
      } else if (edit.kind === "text") {
        edits.delete(id);
        editStateNeedsEmit = true;
      }
    }
  };

  const setActiveReference = (reference) => {
    activeReference = reference || null;
    selectedElement = activeReference?.element || null;
    selectedBaseline = activeReference?.baseline || null;
    selectedIdentity = activeReference?.identity || null;
  };

  const updateActiveReference = () => {
    if (!activeReference) return;
    activeReference.element = selectedElement;
    activeReference.baseline = selectedBaseline;
    activeReference.identity = selectedIdentity;
  };

  const refreshSelectionForCapture = (element) => {
    const selectors = selectorsFor(element);
    captureSelectionValid = selectors.length > 0;
    if (!captureSelectionValid) return false;
    const identityChanged = selectors[0] !== selectedBaseline.selector
      || selectors.length !== selectedBaseline.selectors.length
      || selectors.some((selector, index) => selector !== selectedBaseline.selectors[index]);
    selectedBaseline = { ...selectedBaseline, selector: selectors[0], selectors };
    selectedIdentity = identityFor(element);
    updateActiveReference();
    if (identityChanged) revision += 1;
    return true;
  };

  const referenceElement = (reference, allowRecovery = false) => {
    if (!reference) return null;
    if (reference === activeReference) return resolveSelectedElement(allowRecovery);
    if (reference.element?.isConnected) return reference.element;
    if (!allowRecovery) return null;
    for (const selector of reference.baseline?.selectors || []) {
      try {
        const candidates = document.querySelectorAll(selector);
        if (candidates.length !== 1 || identityFor(candidates[0]) !== reference.identity) continue;
        const recoveredBaseline = baselineFor(candidates[0]);
        if (!recoveredBaseline) continue;
        reference.element = candidates[0];
        reference.baseline = recoveredBaseline;
        reference.identity = identityFor(candidates[0]);
        return candidates[0];
      } catch (_) {}
    }
    reference.element = null;
    return null;
  };

  const selectionSnapshotFor = (reference) => {
    const element = referenceElement(reference, captureHidden);
    if (!element || !reference?.baseline) return null;
    if (captureHidden && reference === activeReference && !refreshSelectionForCapture(element)) return null;
    if (captureHidden && reference !== activeReference) {
      const selectors = selectorsFor(element);
      if (!selectors.length) return null;
      reference.baseline = { ...reference.baseline, selector: selectors[0], selectors };
      reference.identity = identityFor(element);
    }
    return {
      ...reference.baseline,
      bounds: rectFor(element),
      viewport: {
        width: globalThis.innerWidth || 0,
        height: globalThis.innerHeight || 0,
        scroll_x: globalThis.scrollX || 0,
        scroll_y: globalThis.scrollY || 0,
      },
    };
  };

  // The inner scroll containers that hold a viewport point, innermost first. A page that scrolls in an
  // element (an app shell's main pane) leaves the window's scroll at 0, so a region also follows these.
  const scrollersAt = (x, y) => {
    const scrollers = [];
    let node = elementUnderPoint(x, y);
    while (node && node.nodeType === 1) {
      if (node !== document.scrollingElement && node !== document.documentElement) {
        const style = getComputedStyle(node);
        const scrolls = (overflow, size, client) => /(auto|scroll|overlay)/.test(overflow) && size > client;
        if (scrolls(style.overflowY, node.scrollHeight, node.clientHeight)
            || scrolls(style.overflowX, node.scrollWidth, node.clientWidth)) scrollers.push(node);
      }
      node = node.parentElement || node.getRootNode?.().host || null;
    }
    return scrollers;
  };

  // The page offset of a region: the window's scroll plus each inner scroller's that holds it. Page
  // points minus this offset are viewport points.
  const regionScroll = (region) => {
    let x = globalThis.scrollX || 0;
    let y = globalThis.scrollY || 0;
    for (const scroller of region?.scrollers || []) {
      if (!scroller.isConnected) continue;
      x += scroller.scrollLeft || 0;
      y += scroller.scrollTop || 0;
    }
    return { x, y };
  };

  // A region's top-left corner in viewport coordinates.
  const regionOrigin = (region) => {
    const scroll = regionScroll(region);
    return { x: region.pageX - scroll.x, y: region.pageY - scroll.y };
  };

  // Annotation snapshots translate page-anchored regions to current viewport
  // coordinates while keeping a stable identity across scrolling.
  const regionSnapshotFor = (region) => {
    const { x, y } = regionOrigin(region);
    const held = (region.elements || []).filter((element) => element.isConnected);
    const heldSelectors = held.map((element) => selectorsFor(element)[0]).filter(Boolean);
    return {
      selector: `@annotation(${region.id})`,
      // The region's own key first, then each element it selects.
      selectors: heldSelectors.length ? [`@annotation(${region.id})`, ...heldSelectors] : [],
      xpath: "",
      tag_name: "region",
      dom_snippet: bounded(held.map((element) => boundedSnippet(element)).join("\n"), maxSnippetCharacters),
      text_content: bounded(held.map((element) => boundedTextValue(element)).filter(Boolean).join("\n"), maxTextCharacters),
      text_editable: false,
      bounds: { x, y, width: region.width, height: region.height },
      viewport: {
        width: globalThis.innerWidth || 0,
        height: globalThis.innerHeight || 0,
        scroll_x: globalThis.scrollX || 0,
        scroll_y: globalThis.scrollY || 0,
      },
      computed_styles: {},
    };
  };

  // A pick is in snapshots once added (Return in its bubble), numbered as its pin is.
  const addedReferences = () => selectedReferences.filter((reference) => reference.added !== false);
  // A region (Region's box, Draw's stroke) is in snapshots once added, as a pick is: its bubble
  // opens when its capture completes (Lucas, 2026-12-04: "doesn't show anywhere to comment").
  const addedRegions = () => regionReferences.filter((region) => region.added !== false);
  const isRegion = (reference) => regionReferences.includes(reference);

  // The number a pick's pin shows: its place among added picks, or the next one for a new pick
  // whose bubble is still open.
  const pickNumber = (reference) => {
    const picks = addedReferences().length;
    if (isRegion(reference)) {
      const index = addedRegions().indexOf(reference);
      return picks + (index >= 0 ? index + 1 : addedRegions().length + 1);
    }
    const index = addedReferences().indexOf(reference);
    return index >= 0 ? index + 1 : picks + addedRegions().length + 1;
  };

  const selectionSnapshots = () => {
    const elementItems = addedReferences()
      .map((reference, index) => {
        const item = selectionSnapshotFor(reference);
        if (!item) return null;
        item.color = selectionColor(reference.colorIndex || 0);
        item.number = index + 1;
        item.comment = reference.comment || "";
        return item;
      })
      .filter(Boolean);
    const regionItems = addedRegions().map((region, index) => {
      const item = regionSnapshotFor(region);
      item.color = selectionColor(region.colorIndex || 0);
      item.number = elementItems.length + index + 1;
      item.comment = region.comment || "";
      return item;
    });
    return elementItems.concat(regionItems);
  };

  const cssDiff = () => {
    if (!selectedBaseline) return "";
    const styleEdits = Array.from(edits.values()).filter((edit) => edit.kind === "style");
    if (!styleEdits.length) return "";
    const lines = [`${selectedBaseline.selector} {`];
    for (const edit of styleEdits) {
      lines.push(`-  ${edit.property}: ${edit.original_value || "<unset>"};`);
      lines.push(`+  ${edit.property}: ${edit.value};`);
    }
    lines.push("}");
    return lines.join("\n");
  };

  const snapshot = () => {
    const selections = selectionSnapshots();
    const selection = selections[selections.length - 1] || null;
    const value = {
      revision,
      enabled,
      selection,
      selections,
      edits: Array.from(edits.values()),
      css_diff: cssDiff(),
    };
    try {
      if (JSON.stringify(value).length <= maxSnapshotCharacters) return value;
    } catch (_) {}
    return { revision, enabled, selection: null, selections: [], edits: [], css_diff: "" };
  };

  const presentationSignature = (value) => JSON.stringify([
    value.enabled, value.selections, value.edits, value.css_diff,
  ]);

  const postSnapshot = (value) => {
    try {
      handler?.postMessage({ type: "snapshot", snapshot: value });
    } catch (_) {}
    return value;
  };

  const emit = () => {
    const value = snapshot();
    // The dock's count moves with every snapshot the chat gets.
    refreshDock();
    lastMutationEmissionSignature = presentationSignature(value);
    return postSnapshot(value);
  };

  const flushMutationEmission = (timestamp) => {
    if (!enabled) {
      mutationEmissionFrame = 0;
      return;
    }
    if (timestamp - lastMutationEmissionAt < mutationEmissionInterval) {
      mutationEmissionFrame = requestAnimationFrame(flushMutationEmission);
      return;
    }
    mutationEmissionFrame = 0;
    lastMutationEmissionAt = timestamp;
    const value = snapshot();
    const signature = presentationSignature(value);
    if (signature === lastMutationEmissionSignature) return;
    lastMutationEmissionSignature = signature;
    postSnapshot(value);
  };

  const scheduleMutationEmission = () => {
    if (!mutationEmissionFrame) mutationEmissionFrame = requestAnimationFrame(flushMutationEmission);
  };

  const cancelMutationEmission = () => {
    if (mutationEmissionFrame) cancelAnimationFrame(mutationEmissionFrame);
    mutationEmissionFrame = 0;
  };

  const resolveSelectedElement = (allowRecovery = false) => {
    if (!selectedBaseline) return null;
    if (selectedElement?.isConnected) return selectedElement;
    if (!allowRecovery) return null;
    for (const selector of selectedBaseline.selectors) {
      try {
        const candidates = document.querySelectorAll(selector);
        if (candidates.length === 1 && identityFor(candidates[0]) === selectedIdentity) {
          const recoveredBaseline = baselineFor(candidates[0]);
          if (!recoveredBaseline) continue;
          selectedElement = candidates[0];
          selectedBaseline = recoveredBaseline;
          selectedIdentity = identityFor(candidates[0]);
          rebaseEdits(recoveredBaseline);
          updateActiveReference();
          return candidates[0];
        }
      } catch (_) {}
    }
    selectedElement = null;
    updateActiveReference();
    return null;
  };

  const rememberStyleOriginal = (element, property) => {
    let originals = styleOriginals.get(element);
    if (!originals) {
      originals = new Map();
      styleOriginals.set(element, originals);
    }
    if (!originals.has(property)) {
      originals.set(property, {
        value: element.style.getPropertyValue(property),
        priority: element.style.getPropertyPriority(property),
      });
    }
  };

  const capturePageStyleMutation = (element) => {
    const originals = styleOriginals.get(element);
    if (!originals) return;
    for (const edit of edits.values()) {
      if (edit.kind !== "style" || !originals.has(edit.property)) continue;
      const value = element.style.getPropertyValue(edit.property);
      const priority = element.style.getPropertyPriority(edit.property);
      if (value !== edit.value || priority !== "important") {
        originals.set(edit.property, { value, priority });
      }
    }
  };

  const restoreStyleProperty = (property) => {
    for (const [element, originals] of styleOriginals) {
      const original = originals.get(property);
      if (!original) continue;
      if (original.value) element.style.setProperty(property, original.value, original.priority);
      else element.style.removeProperty(property);
      originals.delete(property);
      if (!originals.size) styleOriginals.delete(element);
    }
  };

  const directTextNodes = (element) => {
    const result = [];
    for (const node of element.childNodes || []) {
      if (node.nodeType === 3) result.push(node);
    }
    return result;
  };

  const rememberTextOriginal = (element) => {
    if (textOriginals.has(element)) return true;
    if (!textIsEditable(element)) return false;
    const originals = new Map();
    for (const node of directTextNodes(element)) originals.set(node, node.nodeValue || "");
    textOriginals.set(element, {
      originals,
      injected: new Set(),
      target: originals.keys().next().value || null,
    });
    return true;
  };

  const restoreTextState = (element, state) => {
    for (const [node, value] of state.originals) {
      if (node.parentNode === element && node.nodeValue !== value) node.nodeValue = value;
    }
    for (const node of state.injected) {
      if (node.parentNode === element) node.remove();
    }
  };

  const restoreText = () => {
    for (const [element, state] of textOriginals) restoreTextState(element, state);
    textOriginals.clear();
  };

  const restoreAndForgetElement = (element) => {
    const styleValues = styleOriginals.get(element);
    if (styleValues) {
      for (const [property, original] of styleValues) {
        if (original.value) element.style.setProperty(property, original.value, original.priority);
        else element.style.removeProperty(property);
      }
      styleOriginals.delete(element);
    }
    const textState = textOriginals.get(element);
    if (!textState) return;
    restoreTextState(element, textState);
    textOriginals.delete(element);
  };

  const applyText = (element, value) => {
    if (!textIsEditable(element)) {
      capturePageTextMutation(element);
      return false;
    }
    if (!rememberTextOriginal(element)) return false;
    const state = textOriginals.get(element);
    const nodes = directTextNodes(element);
    for (const node of nodes) {
      if (!state.originals.has(node) && !state.injected.has(node)) {
        state.originals.set(node, node.nodeValue || "");
      }
    }
    if (state.target?.parentNode !== element) state.target = nodes[0] || null;
    if (!state.target) {
      state.target = document.createTextNode("");
      state.injected.add(state.target);
      element.appendChild(state.target);
      nodes.push(state.target);
    }
    for (const node of nodes) {
      const nextValue = node === state.target ? value : "";
      if (node.nodeValue !== nextValue) node.nodeValue = nextValue;
    }
    return true;
  };

  const capturePageTextMutation = (element) => {
    const edit = edits.get("text:text-content");
    if (!edit || edit.kind !== "text") return false;
    const state = textOriginals.get(element);
    if (!state) return false;
    const expectedValue = (node) => node === state.target ? edit.value : "";
    for (const [node] of state.originals) {
      if (node.parentNode !== element) {
        state.originals.delete(node);
      } else if (node.nodeValue !== expectedValue(node)) {
        state.originals.set(node, node.nodeValue || "");
      }
    }
    for (const node of state.injected) {
      if (node.parentNode !== element) {
        state.injected.delete(node);
      } else if (node.nodeValue !== expectedValue(node)) {
        state.injected.delete(node);
        state.originals.set(node, node.nodeValue || "");
      }
    }
    if (!textIsEditable(element)) {
      edits.delete(edit.id);
      restoreTextState(element, state);
      textOriginals.delete(element);
      return true;
    }
    const nodes = directTextNodes(element);
    for (const node of nodes) {
      if (!state.originals.has(node) && !state.injected.has(node)) {
        state.originals.set(node, node.nodeValue || "");
      }
    }
    if (state.target?.parentNode !== element) state.target = nodes[0] || null;
    return false;
  };

  const applyEditsTo = (element) => {
    for (const edit of edits.values()) {
      if (edit.kind === "style") {
        rememberStyleOriginal(element, edit.property);
        if (element.style.getPropertyValue(edit.property) !== edit.value
            || element.style.getPropertyPriority(edit.property) !== "important") {
          element.style.setProperty(edit.property, edit.value, "important");
        }
      } else if (edit.kind === "text") {
        if (!applyText(element, edit.value)) edits.delete(edit.id);
      }
    }
  };

  const restoreAll = () => {
    for (const property of new Set(Array.from(edits.values()).filter((edit) => edit.kind === "style").map((edit) => edit.property))) {
      restoreStyleProperty(property);
    }
    restoreText();
    edits.clear();
  };

  const box = (className, color) => {
    const element = document.createElement("div");
    element.className = className;
    Object.assign(element.style, {
      display: "none",
      position: "fixed",
      pointerEvents: "none",
      boxSizing: "border-box",
      background: color,
    });
    return element;
  };

  const annotationPolyline = () => {
    const path = document.createElementNS("http://www.w3.org/2000/svg", "polyline");
    path.setAttribute("fill", "none");
    path.setAttribute("stroke-width", "2.5");
    path.setAttribute("stroke-linecap", "round");
    path.setAttribute("stroke-linejoin", "round");
    return path;
  };

  const createOverlay = () => {
    if (overlayHost?.isConnected) return;
    overlayHost = document.createElement("div");
    overlayHost.setAttribute("data-cmux-design-mode", "overlay");
    overlayHost.style.setProperty("all", "initial", "important");
    overlayHost.style.setProperty("position", "fixed", "important");
    overlayHost.style.setProperty("inset", "0", "important");
    overlayHost.style.setProperty("pointer-events", "auto", "important");
    overlayHost.style.setProperty("z-index", "2147483647", "important");
    const shadow = overlayHost.attachShadow({ mode: "closed" });

    const shield = document.createElement("div");
    Object.assign(shield.style, {
      display: "block",
      position: "fixed",
      inset: "0",
      pointerEvents: "auto",
      cursor: "crosshair",
      background: "transparent",
    });

    const margin = box("margin", "transparent");
    const border = box("border", "transparent");
    const padding = box("padding", "transparent");
    const content = box("content", "rgba(10, 132, 255, 0.13)");
    content.style.outline = "1.5px solid rgb(10, 132, 255)";
    content.style.outlineOffset = "-1px";

    const selectionLayer = document.createElement("div");
    Object.assign(selectionLayer.style, {
      position: "fixed",
      inset: "0",
      pointerEvents: "none",
    });

    const badge = document.createElement("div");
    Object.assign(badge.style, {
      display: "none",
      position: "fixed",
      pointerEvents: "none",
      maxWidth: "min(520px, calc(100vw - 16px))",
      padding: "5px 10px",
      borderRadius: "6px",
      color: "white",
      background: "rgb(10, 132, 255)",
      boxShadow: "0 2px 8px rgba(0, 0, 0, 0.35)",
      font: "600 12px/1.3 -apple-system, BlinkMacSystemFont, sans-serif",
      whiteSpace: "nowrap",
      overflow: "hidden",
      textOverflow: "ellipsis",
    });

    const marqueeBox = document.createElement("div");
    Object.assign(marqueeBox.style, {
      display: "none",
      position: "fixed",
      pointerEvents: "none",
      boxSizing: "border-box",
      border: "1.5px dashed rgba(10, 132, 255, 0.85)",
      borderRadius: "3px",
      background: "rgba(10, 132, 255, 0.07)",
    });

    const svgNS = "http://www.w3.org/2000/svg";
    const regionInkSvg = document.createElementNS(svgNS, "svg");
    Object.assign(regionInkSvg.style, {
      display: "none",
      position: "fixed",
      inset: "0",
      width: "100vw",
      height: "100vh",
      pointerEvents: "none",
    });

    // The active stroke is isolated while native captures its context. After
    // completion, the same page-anchored points move into `regionInkSvg`.
    const strokeSvg = document.createElementNS(svgNS, "svg");
    Object.assign(strokeSvg.style, {
      display: "none",
      position: "fixed",
      inset: "0",
      width: "100vw",
      height: "100vh",
      pointerEvents: "none",
    });
    const strokePath = annotationPolyline();
    strokePath.setAttribute("stroke", "rgb(10, 132, 255)");
    strokeSvg.append(strokePath);

    // The pins and the comment bubble: styled in the closed root, so the page's CSS never reaches them.
    const style = document.createElement("style");
    style.textContent = bubbleStyles;
    const pinLayer = document.createElement("div");
    Object.assign(pinLayer.style, { position: "fixed", inset: "0", pointerEvents: "none" });
    const bubble = document.createElement("div");
    bubble.className = "bubble";
    bubble.setAttribute("data-cmux-bubble", "");
    bubble.setAttribute("role", "dialog");
    const bubbleHead = document.createElement("div");
    bubbleHead.className = "head";
    const bubbleNumber = document.createElement("span");
    bubbleNumber.className = "num";
    const bubbleWhat = document.createElement("span");
    bubbleWhat.className = "what";
    bubbleHead.append(bubbleNumber, bubbleWhat);
    const field = document.createElement("textarea");
    field.rows = 1;
    field.spellcheck = true;
    field.setAttribute("aria-label", strings.placeholder);
    const bubbleHint = document.createElement("div");
    bubbleHint.className = "hint";
    bubbleHint.setAttribute("aria-hidden", "true");
    // The agent chat's comment editor (webviews annotations/AnnotationOverlay.tsx): a new pick's 44 px
    // pill with its round Add button; an added pick's editor with Delete, Cancel and Save under it.
    const bubbleButton = (className, icon, act) => {
      const button = document.createElement("button");
      button.type = "button";
      button.className = className;
      if (icon) button.innerHTML = icon;
      // The field keeps focus; the press acts on release, as the chat's buttons do.
      button.addEventListener("pointerdown", (event) => { event.preventDefault(); event.stopPropagation(); });
      button.addEventListener("mousedown", (event) => { event.preventDefault(); event.stopPropagation(); });
      button.addEventListener("click", (event) => {
        event.preventDefault();
        event.stopPropagation();
        if (draft) act();
      });
      return button;
    };
    const icon = (paths) => `<svg viewBox="0 0 24 24" width="16" height="16" aria-hidden="true" focusable="false">${paths
      .map((d) => `<path d="${d}" fill="none" stroke="currentColor" stroke-width="1.875" stroke-linecap="round" stroke-linejoin="round"></path>`)
      .join("")}</svg>`;
    const shared = (paths) => `<svg viewBox="0 0 24 24" width="14" height="14" aria-hidden="true" focusable="false">${paths
      .map((d) => `<path d="${d}" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"></path>`)
      .join("")}</svg>`;
    const bubbleSubmit = bubbleButton("submit", icon(["M5.25 12.169L9.638 16.557L18.75 7.444"]), () => finishDraft(true));
    const bubbleFooter = document.createElement("div");
    bubbleFooter.className = "footer";
    const bubbleDelete = bubbleButton("delete", icon([
      "M4 7L20 7M9.5 7L9.5 5C9.5 4.172 10.172 3.5 11 3.5L13 3.5C13.828 3.5 14.5 4.172 14.5 5L14.5 7",
      "M6 7L6.85 19.1C6.903 19.889 7.559 20.502 8.35 20.5L15.65 20.5C16.441 20.502 17.097 19.889 17.15 19.1L18 7",
      "M10 10.5L10 16.5M14 10.5L14 16.5",
    ]), () => removeDraftPick());
    const bubbleSpacer = document.createElement("span");
    bubbleSpacer.className = "spacer";
    const bubbleCancel = bubbleButton("cancel", "", () => finishDraft(false));
    const bubbleSave = bubbleButton("save", "", () => finishDraft(true));
    bubbleFooter.append(bubbleDelete, bubbleSpacer, bubbleCancel, bubbleSave);
    bubble.append(bubbleHead, field, bubbleHint, bubbleSubmit, bubbleFooter);
    const threadLayer = document.createElement("div");
    Object.assign(threadLayer.style, { position: "fixed", inset: "0", pointerEvents: "none" });

    // The dock (Lucas, 2026-12-04, the lab's "icon dock"): the four modes, the count of picks, Done.
    const dockIcons = {
      select: icon(["M6.5 4.5L18 11.2L12.6 12.6L10.2 18L6.5 4.5Z"]),
      region: `<svg viewBox="0 0 24 24" width="16" height="16" aria-hidden="true" focusable="false"><rect x="4.5" y="5.5" width="15" height="13" rx="2" fill="none" stroke="currentColor" stroke-width="1.875" stroke-dasharray="3 2.6"></rect></svg>`,
      draw: icon(["M4.5 17.5C7 13.5 9 17 11 14S12.5 7 15 6S19 7.5 18.5 10"]),
      erase: icon(["M9 19.5H19.5", "M4.9 14.6L12.6 6.9C13.4 6.1 14.6 6.1 15.4 6.9L17.6 9.1C18.4 9.9 18.4 11.1 17.6 11.9L10.9 18.6H8.4L4.9 15.1C4.7 14.9 4.7 14.7 4.9 14.6Z"]),
      measure: icon(["M4.5 15.5L15.5 4.5L19.5 8.5L8.5 19.5Z", "M7.5 12.5L9.5 14.5", "M10.5 9.5L12 11", "M13.5 6.5L15.5 8.5"]),
      done: icon(["M7 7L17 17", "M17 7L7 17"]),
      grip: `<svg viewBox="0 0 24 24" width="16" height="16" aria-hidden="true" focusable="false"><g fill="currentColor"><circle cx="9" cy="6" r="1.6"></circle><circle cx="15" cy="6" r="1.6"></circle><circle cx="9" cy="12" r="1.6"></circle><circle cx="15" cy="12" r="1.6"></circle><circle cx="9" cy="18" r="1.6"></circle><circle cx="15" cy="18" r="1.6"></circle></g></svg>`,
      caretUp: icon(["M8 14L12 10L16 14"]),
      caretDown: icon(["M8 10L12 14L16 10"]),
      check: icon(["M5.5 12.5L10 17L18.5 7.5"]),
      // The menu rows' icons: the shared set's line icons (webviews cmuxIcons.json agent.chat,
      // tab.terminal, agent.chief), as the markdown viewer's send menu draws them.
      chat: shared(["M8 16.5L6.5 16.5C4.843 16.5 3.5 15.157 3.5 13.5L3.5 7.5C3.5 5.843 4.843 4.5 6.5 4.5L17.5 4.5C19.157 4.5 20.5 5.843 20.5 7.5L20.5 13.5C20.5 15.157 19.157 16.5 17.5 16.5L12 16.5L8 19.5Z", "M9.5 9L9.5 10.5M14.5 9L14.5 10.5"]),
      terminal: shared(["M4.5 6L10.5 12L4.5 18M13 18L19.5 18"]),
      chief: shared(["M4.5 16.5L3.5 6.5L8 10.5L12 4.5L16 10.5L20.5 6.5L19.5 16.5Z", "M5 19.5L19 19.5"]),
    };
    const dock = document.createElement("div");
    dock.className = "dock";
    dock.setAttribute("role", "toolbar");
    const dockSlide = document.createElement("span");
    dockSlide.className = "slide";
    dock.append(dockSlide);
    let tipTimer = 0;
    let tipCool = 0;
    const dockButton = (name, key, act) => {
      const button = document.createElement("button");
      button.type = "button";
      button.innerHTML = `${dockIcons[name]}<span class="tip"><span class="tip-text"></span><kbd>${key}</kbd></span>`;
      button.addEventListener("pointerdown", (event) => { event.preventDefault(); event.stopPropagation(); });
      button.addEventListener("mousedown", (event) => { event.preventDefault(); event.stopPropagation(); });
      button.addEventListener("click", (event) => {
        event.preventDefault();
        event.stopPropagation();
        act();
      });
      // The first tooltip waits; while one shows, the next one opens at once.
      button.addEventListener("pointerenter", () => {
        clearTimeout(tipTimer);
        clearTimeout(tipCool);
        const open = () => {
          for (const other of dock.querySelectorAll("button[data-tip-open]")) other.removeAttribute("data-tip-open");
          button.setAttribute("data-tip-open", "");
        };
        if (dock.hasAttribute("data-instant")) open();
        else tipTimer = setTimeout(() => { open(); dock.setAttribute("data-instant", ""); }, 500);
      });
      button.addEventListener("pointerleave", () => {
        clearTimeout(tipTimer);
        button.removeAttribute("data-tip-open");
        tipCool = setTimeout(() => dock.removeAttribute("data-instant"), 300);
      });
      return button;
    };
    const dockButtons = new Map();
    for (const [mode, key] of [["select", "V"], ["region", "R"], ["draw", "D"], ["erase", "E"]]) {
      const button = dockButton(mode, key, () => setInteractionMode(mode));
      button.setAttribute("aria-pressed", "false");
      dockButtons.set(mode, button);
      dock.append(button);
    }
    // Measure is no mode of the dock's: it takes the page over until Escape (BrowserMeasureScript).
    const dockMeasure = dockButton("measure", "M", requestMeasure);
    dock.append(dockMeasure);
    const dockSeparator = document.createElement("span");
    dockSeparator.className = "sep";
    const dockCount = document.createElement("span");
    dockCount.className = "count";
    const dockClose = dockButton("done", "esc", () => {
      try { handler?.postMessage({ type: "exit_requested" }); } catch (_) {}
    });
    // The handle moves the dock; a double click puts it back at the bottom's middle.
    const dockGrip = document.createElement("button");
    dockGrip.type = "button";
    dockGrip.className = "grip";
    dockGrip.innerHTML = dockIcons.grip;
    dockGrip.addEventListener("pointerdown", startDockDrag);
    dockGrip.addEventListener("mousedown", (event) => { event.preventDefault(); event.stopPropagation(); });
    dockGrip.addEventListener("click", (event) => { event.preventDefault(); event.stopPropagation(); });
    dockGrip.addEventListener("dblclick", (event) => {
      event.preventDefault();
      event.stopPropagation();
      dockPosition = null;
      placeDock();
    });
    dock.insertBefore(dockGrip, dockSlide);
    // Send and its caret: one blue pill, split by a hairline.
    const dockSendGroup = document.createElement("span");
    dockSendGroup.className = "sendgroup";
    const dockSend = dockButton("done", "⌘↩", () => sendAll());
    dockSend.className = "send";
    dockSend.firstChild.replaceWith(document.createElement("span"));
    dockSend.firstChild.className = "send-label";
    // The keys after the word, quieter, as the markdown viewer's Send; its tip keeps only the target.
    const dockSendKey = document.createElement("kbd");
    dockSendKey.className = "send-key";
    dockSendKey.setAttribute("aria-hidden", "true");
    dockSendKey.textContent = "⌘↩";
    dockSend.firstChild.after(dockSendKey);
    dockSend.querySelector(".tip kbd")?.remove();
    const dockCaret = dockButton("caretUp", "⌥↩", () => (targetMenuOpen() ? closeTargetMenu() : openTargetMenu(false)));
    dockCaret.className = "caret";
    dockCaret.setAttribute("aria-haspopup", "menu");
    dockSendGroup.append(dockSend, dockCaret);
    dock.append(dockSeparator, dockCount, dockSendGroup, dockClose);
    // The caret's menu: where Send goes.
    const targetMenu = document.createElement("div");
    targetMenu.className = "menu targets";
    targetMenu.setAttribute("role", "menu");
    targetMenu.addEventListener("pointerleave", () => setTargetActive(-1));
    dock.addEventListener("pointerenter", () => askTargets());

    // The right-click menu (react-grab's rows).
    const menu = document.createElement("div");
    menu.className = "menu";
    menu.setAttribute("role", "menu");
    const menuHead = document.createElement("div");
    menuHead.className = "menu-head";
    menu.append(menuHead);
    const menuButtons = new Map();
    for (const [action, key] of [["comment", "↵"], ["copy", "C"], ["picture", "P"], ["html", ""], ["selector", ""], ["-", ""], ["parent", "↑"]]) {
      if (action === "-") {
        menu.append(document.createElement("hr"));
        continue;
      }
      const button = document.createElement("button");
      button.type = "button";
      button.setAttribute("role", "menuitem");
      button.append(document.createElement("span"));
      if (key) {
        const shortcut = document.createElement("kbd");
        shortcut.textContent = key;
        button.append(shortcut);
      }
      button.addEventListener("pointerdown", (event) => { event.preventDefault(); event.stopPropagation(); });
      button.addEventListener("mousedown", (event) => { event.preventDefault(); event.stopPropagation(); });
      button.addEventListener("click", (event) => {
        event.preventDefault();
        event.stopPropagation();
        runMenuAction(action);
      });
      menuButtons.set(action, button);
      menu.append(button);
    }

    shadow.append(
      style,
      shield,
      regionInkSvg,
      selectionLayer,
      marqueeBox,
      strokeSvg,
      margin,
      border,
      padding,
      content,
      badge,
      pinLayer,
      threadLayer,
      bubble,
      menu,
      targetMenu,
      dock,
    );
    document.documentElement.appendChild(overlayHost);
    overlay = {
      shadow, shield, selectionLayer, selectionOutlines: [], regionOutlines: [], marqueeBox,
      regionInkSvg, regionInkPaths: [], strokeSvg, strokePath,
      margin, border, padding, content, badge,
      pinLayer, pins: [], threadLayer, threadCards: [], bubble, bubbleNumber, bubbleWhat, field, bubbleHint,
      bubbleSubmit, bubbleDelete, bubbleCancel, bubbleSave,
      dock, dockSlide, dockButtons, dockMeasure, dockCount, dockClose, menu, menuHead, menuButtons, boxOutlines: [],
      dockGrip, dockSendGroup, dockSend, dockCaret, targetMenu, dockIcons,
    };
    // The slide starts under Select without sliding there.
    dockSlide.style.transition = "none";
    refreshDock();
    void dock.offsetWidth;
    dockSlide.style.transition = "";
  };

  // The bubble and pins are the agent chat's comment editor and markers (webviews
  // annotations/annotations.css, measured in the app): a 294 px editor, 22 px corner, its field 16 px
  // in with one 24 px line of 13 px text; the 25 px blue teardrop marker. On a web page the editor's
  // fill is near solid (0.97, not the chat's 0.88), blurs what is under it and casts a soft shadow, as
  // no app surface is beneath it and page text showed through.
  const bubbleStyles = `
    .bubble { position: fixed; display: none; box-sizing: border-box; width: 294px; max-width: calc(100vw - 16px);
      padding: 0; border-radius: 22px; background: rgba(254, 255, 255, 0.97); color: rgb(0, 0, 0);
      -webkit-backdrop-filter: blur(20px) saturate(1.6); backdrop-filter: blur(20px) saturate(1.6);
      box-shadow: inset 0 1px 0 rgba(255, 255, 255, 0.6), inset 0 0 0 1px rgba(0, 0, 0, 0.14), 0 12px 32px rgba(0, 0, 0, 0.16);
      font: 13px/24px -apple-system, BlinkMacSystemFont, system-ui, sans-serif; -webkit-font-smoothing: antialiased;
      pointer-events: auto; cursor: auto; text-align: left; transform-origin: var(--origin, top left); }
    .bubble[data-open] { display: block; animation: cmux-bubble-in 160ms cubic-bezier(0.23, 1, 0.32, 1); }
    @keyframes cmux-bubble-in { from { opacity: 0; transform: translateY(var(--from, -4px)) scale(0.96); } to { opacity: 1; transform: none; } }
    @keyframes cmux-bubble-fade { from { opacity: 0; } to { opacity: 1; } }
    .head, .hint { display: none; }
    textarea { display: block; box-sizing: border-box; width: calc(100% - 60px); height: 24px; max-height: 128px;
      margin: 10px 44px 10px 16px; padding: 0; border: 0; outline: none; resize: none; overflow-y: auto;
      background: transparent; color: inherit; font: inherit; }
    .bubble[data-mode="edit"] textarea { width: calc(100% - 32px); margin-right: 16px; }
    textarea::placeholder { color: rgb(97, 97, 97); }
    .bubble button { box-sizing: border-box; margin: 0; font: inherit; cursor: default; }
    .bubble button svg { display: block; }
    .submit { position: absolute; right: 8px; bottom: 8px; display: flex; width: 28px; height: 28px; align-items: center;
      justify-content: center; padding: 0; border: 0; border-radius: 50%; background: rgb(0, 0, 0); color: rgb(254, 255, 255); }
    .bubble[data-mode="edit"] .submit { display: none; }
    .footer { display: none; align-items: flex-start; gap: 8px; padding: 0 12px 16px 8px; }
    .bubble[data-mode="edit"] .footer { display: flex; }
    .spacer { flex: 1; }
    .delete { display: flex; width: 28px; height: 28px; align-items: center; justify-content: center; padding: 0; border: 0;
      border-radius: 50%; background: transparent; color: rgb(97, 97, 97); }
    .cancel, .save { height: 28px; padding: 0 8px; border-radius: 999px; font-size: 13px; line-height: 26px; }
    .cancel { border: 1px solid rgba(0, 0, 0, 0.14); background: transparent; color: rgb(0, 0, 0); }
    .save { border: 1px solid transparent; background: rgb(0, 0, 0); color: rgb(254, 255, 255); }
    .delete:hover, .cancel:hover { background: rgba(0, 0, 0, 0.08); }
    .delete:hover { color: rgb(0, 0, 0); }
    .submit:hover, .save:hover { background: rgba(0, 0, 0, 0.8); }
    .pin { position: fixed; display: none; box-sizing: border-box; width: 25px; height: 25px; padding: 0;
      border-radius: 50% 50% 50% 4px; background: rgb(2, 133, 255); outline: 1px solid rgb(255, 255, 255); color: rgb(255, 255, 255);
      font: 700 11px/25px -apple-system, BlinkMacSystemFont, "SF Pro Text", "SF Pro", sans-serif; text-align: center;
      font-variant-numeric: tabular-nums; -webkit-font-smoothing: antialiased; pointer-events: none;
      transform-origin: bottom left; animation: cmux-pin-in 160ms cubic-bezier(0.23, 1, 0.32, 1); }
    .pin[data-draft] { opacity: 0.85; }
    .thread { position: fixed; display: none; box-sizing: border-box; width: 264px; max-width: calc(100vw - 16px);
      max-height: 220px; overflow-y: auto; padding: 7px 10px 8px; border-radius: 10px; background: rgba(255, 255, 255, 0.98);
      color: rgba(0, 0, 0, 0.88); border: 0.5px solid rgba(0, 0, 0, 0.14);
      box-shadow: 0 8px 24px rgba(0, 0, 0, 0.14), 0 1px 4px rgba(0, 0, 0, 0.08);
      font: 12px/17px -apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif; -webkit-font-smoothing: antialiased;
      pointer-events: auto; cursor: auto; text-align: left; animation: cmux-bubble-fade 120ms ease-out; }
    .thread .state { display: flex; align-items: center; gap: 6px; font-size: 11px; line-height: 16px; font-weight: 600;
      color: rgba(0, 0, 0, 0.5); }
    .thread[data-state="sending"] .state::before, .thread[data-state="sent"] .state::before { content: ""; width: 6px; height: 6px;
      border-radius: 3px; background: rgb(10, 132, 255); animation: cmux-thread-pulse 1.2s ease-in-out infinite; }
    @keyframes cmux-thread-pulse { 0%, 100% { opacity: 0.35; } 50% { opacity: 1; } }
    .thread .reply { margin-top: 3px; white-space: pre-wrap; overflow-wrap: anywhere; }
    .thread .reply:empty { display: none; }
    .thread .resolve { display: none; margin-top: 6px; padding: 2px 8px; border: 0.5px solid rgba(0, 0, 0, 0.2); border-radius: 6px;
      background: transparent; color: inherit; font: inherit; font-size: 11px; cursor: pointer; }
    .thread[data-state="sent"] .resolve, .thread[data-state="answered"] .resolve, .thread[data-state="failed"] .resolve { display: inline-block; }
    @keyframes cmux-pin-in { from { opacity: 0; transform: scale(0.6); } to { opacity: 1; transform: none; } }
    .dock { position: fixed; left: 50%; bottom: 16px; display: flex; box-sizing: border-box; height: 40px; padding: 4px; gap: 2px;
      align-items: center; border-radius: 20px; background: rgba(254, 255, 255, 0.97); color: rgba(0, 0, 0, 0.72);
      -webkit-backdrop-filter: blur(20px) saturate(1.6); backdrop-filter: blur(20px) saturate(1.6);
      box-shadow: inset 0 1px 0 rgba(255, 255, 255, 0.6), inset 0 0 0 1px rgba(0, 0, 0, 0.14), 0 12px 32px rgba(0, 0, 0, 0.16);
      font: 12px/16px -apple-system, BlinkMacSystemFont, system-ui, sans-serif; -webkit-font-smoothing: antialiased;
      pointer-events: auto; cursor: default; user-select: none; -webkit-user-select: none; transform: translateX(-50%);
      animation: cmux-dock-in 220ms cubic-bezier(0.32, 0.72, 0, 1); }
    @keyframes cmux-dock-in { from { opacity: 0; transform: translate(-50%, 8px) scale(0.97); } to { opacity: 1; transform: translateX(-50%); } }
    .dock button { position: relative; z-index: 1; display: flex; box-sizing: border-box; width: 32px; height: 32px; margin: 0; padding: 0;
      align-items: center; justify-content: center; border: 0; border-radius: 16px; background: transparent; color: inherit;
      font: inherit; cursor: default; transition: color 150ms ease, background-color 150ms ease, scale 150ms ease-out; }
    .dock button svg { display: block; }
    .dock button:active { scale: 0.96; }
    .dock button[aria-pressed="true"] { color: rgb(255, 255, 255); }
    @media (hover: hover) and (pointer: fine) {
      .dock button:not([aria-pressed="true"]):hover { background: rgba(0, 0, 0, 0.06); color: rgb(0, 0, 0); }
    }
    .dock .slide { position: absolute; z-index: 0; left: 0; top: 4px; width: 32px; height: 32px; border-radius: 16px;
      background: rgb(10, 132, 255); will-change: transform; transition: transform 200ms cubic-bezier(0.645, 0.045, 0.355, 1); }
    .dock .sep { width: 1px; height: 16px; margin: 0 4px; background: rgba(0, 0, 0, 0.14); }
    .dock .count { padding: 0 8px 0 4px; font-weight: 600; line-height: 32px; white-space: nowrap; font-variant-numeric: tabular-nums; }
    .dock .count[data-zero] { opacity: 0.45; }
    .dock[data-moved] { bottom: auto; transform: none; animation: none; }
    .dock .grip { width: 20px; border-radius: 10px; opacity: 0.55; cursor: grab; }
    .dock .grip:active { scale: none; cursor: grabbing; }
    .dock[data-dragging] .grip { cursor: grabbing; }
    .dock .sendgroup { display: flex; height: 32px; margin-inline-start: 2px; border-radius: 16px; background: rgb(10, 132, 255);
      color: rgb(255, 255, 255); transition: opacity 150ms ease; }
    .dock .sendgroup[data-off] { opacity: 0.4; }
    .dock .sendgroup button { color: rgb(255, 255, 255); }
    .dock .send { width: auto; gap: 8px; padding: 0 12px 0 16px; border-radius: 16px 0 0 16px; font-size: 13px; font-weight: 500; line-height: 32px; }
    .dock .send-key { font: inherit; opacity: 0.6; }
    .dock .caret { width: 26px; border-radius: 0 16px 16px 0; box-shadow: inset 1px 0 0 rgba(255, 255, 255, 0.28); }
    @media (hover: hover) and (pointer: fine) {
      .dock .sendgroup button:hover, .dock .caret[aria-expanded="true"] { background: rgba(255, 255, 255, 0.14); color: rgb(255, 255, 255); }
    }
    .dock[data-below] .tip { bottom: auto; top: calc(100% + 10px); transform-origin: top center; }
    .dock[data-menu] .tip, .dock[data-dragging] .tip { opacity: 0; }
    /* The send menu, as the markdown viewer's (the shared menu grid): the 14 px icon 15 in from the
       menu's edge, the name 6 after it, the check at the trailing edge; one neutral fill at a time: the
       row under the pointer or keys, else the target Send goes to now. */
    .targets { min-width: 220px; max-width: 300px; }
    .targets .menu-head { padding: 4px 10px 6px; }
    .targets button { gap: 6px; padding: 0 10px; }
    .targets button:hover, .targets button[data-active] { background: rgba(0, 0, 0, 0.08); color: inherit; }
    .targets:not(:has(button[data-active], button:hover)) button[aria-checked="true"] { background: rgba(0, 0, 0, 0.08); }
    .targets .ico { display: flex; flex: none; color: rgba(0, 0, 0, 0.55); }
    .targets .ico svg, .targets .check svg { width: 14px; height: 14px; }
    .targets .name { min-width: 0; flex: 1; overflow: hidden; white-space: nowrap; text-overflow: ellipsis; }
    .targets .check { display: flex; width: 14px; flex: none; margin-left: auto; padding-left: 10px; box-sizing: content-box; }
    .tip { position: absolute; left: 50%; bottom: calc(100% + 10px); display: flex; gap: 6px; align-items: center; padding: 4px 8px;
      border-radius: 8px; background: rgba(30, 30, 30, 0.97); color: rgb(255, 255, 255); white-space: nowrap; pointer-events: none;
      box-shadow: 0 4px 12px rgba(0, 0, 0, 0.2); opacity: 0; transform: translateX(-50%) scale(0.97); transform-origin: bottom center;
      transition: opacity 125ms ease-out, transform 125ms ease-out; }
    .tip kbd { font: inherit; opacity: 0.55; text-transform: uppercase; }
    .dock button[data-tip-open] .tip { opacity: 1; transform: translateX(-50%); }
    .dock[data-instant] .tip { transition-duration: 0ms; }
    .menu { position: fixed; display: none; box-sizing: border-box; min-width: 200px; max-width: 280px; padding: 5px; border-radius: 12px;
      background: rgba(254, 255, 255, 0.97); color: rgb(0, 0, 0);
      -webkit-backdrop-filter: blur(20px) saturate(1.6); backdrop-filter: blur(20px) saturate(1.6);
      box-shadow: inset 0 1px 0 rgba(255, 255, 255, 0.6), inset 0 0 0 1px rgba(0, 0, 0, 0.14), 0 12px 32px rgba(0, 0, 0, 0.16);
      font: 13px/16px -apple-system, BlinkMacSystemFont, system-ui, sans-serif; -webkit-font-smoothing: antialiased;
      pointer-events: auto; cursor: default; user-select: none; -webkit-user-select: none; transform-origin: var(--origin, left top); }
    .menu[data-open] { animation: cmux-menu-in 150ms ease-out; }
    @keyframes cmux-menu-in { from { opacity: 0; transform: scale(0.95); } to { opacity: 1; transform: none; } }
    .menu-head { padding: 4px 9px 6px; font-size: 11px; color: rgba(0, 0, 0, 0.5); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
    .menu button { display: flex; box-sizing: border-box; width: 100%; height: 24px; margin: 0; padding: 0 9px; gap: 16px; align-items: center;
      border: 0; border-radius: 6px; background: transparent; color: inherit; font: inherit; text-align: left; cursor: default; }
    .menu button:hover { background: rgb(10, 132, 255); color: rgb(255, 255, 255); }
    .menu button kbd { margin-left: auto; font: inherit; opacity: 0.5; }
    .menu button:hover kbd { opacity: 0.85; }
    .menu hr { height: 1px; margin: 4px 8px; border: 0; background: rgba(0, 0, 0, 0.1); }
    @media (prefers-color-scheme: dark) {
      .dock, .menu { background: rgba(30, 30, 30, 0.97); color: rgb(255, 255, 255);
        box-shadow: inset 0 1px 0 rgba(255, 255, 255, 0.24), inset 0 0 0 1px rgba(255, 255, 255, 0.18), 0 12px 32px rgba(0, 0, 0, 0.5); }
      .dock { color: rgba(255, 255, 255, 0.75); }
      .dock .sep { background: rgba(255, 255, 255, 0.16); }
      .menu-head { color: rgba(255, 255, 255, 0.5); }
      .menu hr { background: rgba(255, 255, 255, 0.12); }
      .targets button:hover, .targets button[data-active],
      .targets:not(:has(button[data-active], button:hover)) button[aria-checked="true"] { background: rgba(255, 255, 255, 0.1); }
      .targets .ico { color: rgba(255, 255, 255, 0.6); }
      .tip { background: rgba(60, 60, 64, 0.98); }
    }
    @media (prefers-color-scheme: dark) and (hover: hover) and (pointer: fine) {
      .dock button:not([aria-pressed="true"]):hover { background: rgba(255, 255, 255, 0.08); color: rgb(255, 255, 255); }
    }
    @media (prefers-color-scheme: dark) {
      .bubble { background: rgba(30, 30, 30, 0.97); color: rgb(255, 255, 255);
        box-shadow: inset 0 1px 0 rgba(255, 255, 255, 0.24), inset 0 0 0 1px rgba(255, 255, 255, 0.18), 0 12px 32px rgba(0, 0, 0, 0.5); }
      textarea::placeholder { color: rgb(170, 170, 170); }
      .submit, .save { background: rgb(255, 255, 255); color: rgb(30, 30, 30); }
      .submit:hover, .save:hover { background: rgba(255, 255, 255, 0.8); }
      .delete { color: rgb(170, 170, 170); }
      .cancel { border-color: rgba(255, 255, 255, 0.14); color: rgb(255, 255, 255); }
      .delete:hover, .cancel:hover { background: rgba(255, 255, 255, 0.08); }
      .delete:hover { color: rgb(255, 255, 255); }
      .thread { background: rgba(40, 40, 43, 0.98); color: rgba(255, 255, 255, 0.92); border-color: rgba(255, 255, 255, 0.16); }
      .thread .state { color: rgba(255, 255, 255, 0.55); }
      .thread .resolve { border-color: rgba(255, 255, 255, 0.24); }
    }
    @media (prefers-reduced-motion: reduce) {
      .bubble[data-open] { animation: cmux-bubble-fade 120ms ease-out; }
      .pin { animation: none; }
      .thread, .thread .state::before { animation: none; }
      .dock, .menu[data-open] { animation: none; }
      .dock .slide, .dock button, .tip, .dock .sendgroup { transition: none; }
      .dock button:active { scale: none; }
    }
  `;

  const hideOverlay = () => {
    if (!overlay) return;
    for (const name of [
      "margin", "border", "padding", "content", "badge", "marqueeBox",
      "regionInkSvg", "strokeSvg",
    ]) {
      overlay[name].style.display = "none";
    }
    for (const outline of overlay.selectionOutlines) outline.style.display = "none";
    for (const outline of overlay.regionOutlines) outline.style.display = "none";
    for (const outline of overlay.boxOutlines) outline.style.display = "none";
    for (const pin of overlay.pins) pin.style.display = "none";
    for (const card of overlay.threadCards) card.style.display = "none";
    overlay.bubble.style.display = "none";
    overlay.dock.style.display = "none";
    overlay.menu.style.display = "none";
    overlay.targetMenu.style.display = "none";
    overlay.shield.style.display = enabled && !captureHidden && !measuring ? "block" : "none";
  };

  const place = (element, rect) => {
    element.style.display = "block";
    element.style.left = `${rect.x}px`;
    element.style.top = `${rect.y}px`;
    element.style.width = `${Math.max(0, rect.width)}px`;
    element.style.height = `${Math.max(0, rect.height)}px`;
  };

  const selectedOutline = () => {
    const element = document.createElement("div");
    Object.assign(element.style, {
      display: "none",
      position: "fixed",
      pointerEvents: "none",
      boxSizing: "border-box",
      border: "1.5px solid rgb(10, 132, 255)",
      borderRadius: "2px",
      background: "transparent",
    });
    return element;
  };

  const annotationOutline = () => {
    const element = document.createElement("div");
    Object.assign(element.style, {
      display: "none",
      position: "fixed",
      pointerEvents: "none",
      boxSizing: "border-box",
      border: "1.5px dashed rgb(10, 132, 255)",
      borderRadius: "14px",
      backgroundColor: "transparent",
      boxShadow: "none",
    });
    return element;
  };

  const refreshSelectedOutlines = () => {
    if (!overlay) return;
    while (overlay.selectionOutlines.length < selectedReferences.length) {
      const outline = selectedOutline();
      overlay.selectionOutlines.push(outline);
      overlay.selectionLayer.append(outline);
    }
    for (let index = 0; index < overlay.selectionOutlines.length; index += 1) {
      const outline = overlay.selectionOutlines[index];
      const reference = selectedReferences[index];
      const element = referenceElement(reference, false);
      if (!element || !reference) {
        outline.style.display = "none";
        continue;
      }
      // The selection's lifetime color, matching its composer pill.
      const tint = selectionColor(reference.colorIndex || 0);
      outline.style.borderColor = tint;
      const isHovered = hoveredSelectionIndex === index;
      outline.style.background = isHovered ? colorWithAlpha(tint, 0.13) : "transparent";
      outline.style.boxShadow = isHovered ? `0 0 0 4px ${colorWithAlpha(tint, 0.55)}` : "none";
      place(outline, element.getBoundingClientRect());
    }
    refreshRegionOutlines();
    refreshPins();
    positionBubble();
  };

  // One numbered pin on each pick's top-left corner, kept inside the viewport.
  const refreshPins = () => {
    if (!overlay) return;
    // Picks first, then regions: a region's pin sits on its box's top-left corner, as a pick's does.
    const marked = [...selectedReferences, ...regionReferences];
    while (overlay.pins.length < marked.length) {
      const pin = document.createElement("div");
      pin.className = "pin";
      pin.setAttribute("data-cmux-pin", "");
      overlay.pins.push(pin);
      overlay.pinLayer.append(pin);
    }
    for (let index = 0; index < overlay.pins.length; index += 1) {
      const pin = overlay.pins[index];
      const reference = marked[index];
      const region = reference && index >= selectedReferences.length ? reference : null;
      const element = reference && !region && referenceElement(reference, false);
      if (!element && !region) {
        pin.style.display = "none";
        continue;
      }
      const rect = region
        ? (({ x, y }) => ({ left: x, top: y }))(regionOrigin(region))
        : element.getBoundingClientRect();
      const key = region ? `@annotation(${region.id})` : reference.baseline?.selector;
      const chatNumber = reference.added === false ? undefined : pinNumbers.get(key);
      pin.textContent = String(chatNumber ?? pickNumber(reference));
      pin.toggleAttribute("data-draft", reference.added === false);
      pin.style.display = "block";
      // The chat's marker: its pointed corner on the element's top-left corner, inside the viewport.
      pin.style.left = `${Math.max(4, Math.min(rect.left, (globalThis.innerWidth || 0) - 29))}px`;
      pin.style.top = `${Math.max(4, Math.min(rect.top - 25, (globalThis.innerHeight || 0) - 29))}px`;
    }
    refreshThreads();
  };

  // A pick's thread card (`setThread`): beside its pin, inside the viewport.
  const threadCard = () => {
    const card = document.createElement("div");
    card.className = "thread";
    card.setAttribute("data-cmux-thread", "");
    card.setAttribute("role", "status");
    const state = document.createElement("div");
    state.className = "state";
    const reply = document.createElement("div");
    reply.className = "reply";
    const resolve = document.createElement("button");
    resolve.className = "resolve";
    resolve.type = "button";
    resolve.addEventListener("click", (event) => {
      event.preventDefault();
      event.stopPropagation();
      if (!event.isTrusted || !card.cmuxSelector) return;
      try { handler?.postMessage({ type: "thread_resolve", selector: card.cmuxSelector }); } catch (_) {}
    });
    card.append(state, reply, resolve);
    card.cmuxParts = { state, reply, resolve };
    return card;
  };

  const refreshThreads = () => {
    if (!overlay) return;
    while (overlay.threadCards.length < selectedReferences.length) {
      const card = threadCard();
      overlay.threadCards.push(card);
      overlay.threadLayer.append(card);
    }
    const viewWidth = globalThis.innerWidth || 0;
    const viewHeight = globalThis.innerHeight || 0;
    for (let index = 0; index < overlay.threadCards.length; index += 1) {
      const card = overlay.threadCards[index];
      const reference = selectedReferences[index];
      const thread = reference?.thread;
      const element = thread && referenceElement(reference, false);
      if (!element) {
        card.style.display = "none";
        card.cmuxSelector = null;
        continue;
      }
      const parts = card.cmuxParts;
      card.cmuxSelector = reference.baseline?.selector || null;
      card.setAttribute("data-state", thread.state);
      parts.state.textContent = strings[thread.state] || strings.sent;
      if (parts.reply.textContent !== thread.reply) parts.reply.textContent = thread.reply;
      parts.resolve.textContent = strings.resolve;
      card.style.display = "block";
      const rect = element.getBoundingClientRect();
      const width = card.offsetWidth || 264;
      const height = card.offsetHeight || 40;
      card.style.left = `${Math.max(8, Math.min(rect.left + 16, viewWidth - width - 8))}px`;
      card.style.top = `${Math.max(8, Math.min(rect.top - 9, viewHeight - height - 8))}px`;
    }
  };

  // The open bubble under its element (above when there is no room below), inside the viewport.
  const positionBubble = () => {
    if (!overlay) return;
    const region = draft && isRegion(draft.reference) ? draft.reference : null;
    const element = draft && !region && referenceElement(draft.reference, false);
    if (!element && !region) {
      overlay.bubble.style.display = "none";
      return;
    }
    overlay.bubble.style.display = "";
    const rect = region
      ? {
        left: regionOrigin(region).x,
        top: regionOrigin(region).y,
        bottom: regionOrigin(region).y + region.height,
      }
      : element.getBoundingClientRect();
    const width = overlay.bubble.offsetWidth || 294;
    const height = overlay.bubble.offsetHeight || 44;
    const viewWidth = globalThis.innerWidth || 0;
    const viewHeight = globalThis.innerHeight || 0;
    const below = rect.bottom + 8;
    const fitsBelow = below + height <= viewHeight - 8;
    const top = fitsBelow ? below : Math.max(8, rect.top - 8 - height);
    // The comment's words start where the element starts (the field's 16 px inset), as the chat's do.
    const left = Math.max(8, Math.min(rect.left - 16, viewWidth - width - 8));
    overlay.bubble.style.left = `${left}px`;
    overlay.bubble.style.top = `${Math.max(8, Math.min(top, viewHeight - height - 8))}px`;
    overlay.bubble.style.setProperty("--from", fitsBelow ? "-4px" : "4px");
    overlay.bubble.style.setProperty("--origin", fitsBelow ? "top left" : "bottom left");
  };

  const refreshRegionOutlines = () => {
    if (!overlay) return;
    drawBoxOutlines(regionReferences.flatMap((region) => region.elements || []));
    while (overlay.regionOutlines.length < regionReferences.length) {
      const outline = annotationOutline();
      overlay.regionOutlines.push(outline);
      overlay.selectionLayer.append(outline);
    }
    for (let index = 0; index < overlay.regionOutlines.length; index += 1) {
      const outline = overlay.regionOutlines[index];
      const region = regionReferences[index];
      if (!region) {
        outline.style.display = "none";
        continue;
      }
      const tint = selectionColor(region.colorIndex || 0);
      const isHovered = hoveredSelectionIndex === selectedReferences.length + index;
      // A box is the marquee it was drawn as; a freehand stroke gets the rounder dashed box around it.
      outline.style.borderRadius = region.box ? "3px" : "14px";
      outline.style.backgroundColor = region.box ? colorWithAlpha(tint, 0.07) : "transparent";
      outline.style.borderColor = region.box ? colorWithAlpha(tint, 0.85) : tint;
      outline.style.boxShadow = isHovered
        ? `0 0 0 4px ${colorWithAlpha(tint, 0.55)}`
        : "none";
      place(outline, {
        ...regionOrigin(region),
        width: region.width,
        height: region.height,
      });
    }
    while (overlay.regionInkPaths.length < regionReferences.length) {
      const path = annotationPolyline();
      overlay.regionInkPaths.push(path);
      overlay.regionInkSvg.append(path);
    }
    let hasVisibleInk = false;
    for (let index = 0; index < overlay.regionInkPaths.length; index += 1) {
      const path = overlay.regionInkPaths[index];
      const region = regionReferences[index];
      if (!region || region.box || region.pagePoints.length < 2) {
        path.style.display = "none";
        path.setAttribute("points", "");
        continue;
      }
      path.setAttribute("stroke", selectionColor(region.colorIndex || 0));
      const scroll = regionScroll(region);
      path.setAttribute(
        "points",
        region.pagePoints
          .map((point) => `${point.x - scroll.x},${point.y - scroll.y}`)
          .join(" "),
      );
      path.style.display = "";
      hasVisibleInk = true;
    }
    overlay.regionInkSvg.style.display = hasVisibleInk ? "block" : "none";
  };

  const annotationInkPoints = () => {
    if (!pendingAnnotation) return marqueePoints;
    const scroll = regionScroll(pendingAnnotation);
    return pendingAnnotation.pagePoints.map((point) => ({
      x: point.x - scroll.x,
      y: point.y - scroll.y,
    }));
  };

  const showAnnotationInkOnly = () => {
    createOverlay();
    if (!overlay) return;
    for (const name of ["margin", "border", "padding", "content", "badge", "marqueeBox"]) {
      overlay[name].style.display = "none";
    }
    for (const outline of overlay.selectionOutlines) outline.style.display = "none";
    for (const outline of overlay.regionOutlines) outline.style.display = "none";
    overlay.regionInkSvg.style.display = "none";
    const points = annotationInkPoints();
    overlay.strokePath.setAttribute(
      "points",
      points.map((point) => `${point.x},${point.y}`).join(" "),
    );
    // A box (Region, Select's drag) shows as the dashed marquee around its held elements, as the
    // lab (Lucas, 2026-12-04: "i want it to look like this instead"); Draw keeps its stroke.
    const box = pendingAnnotation ? pendingAnnotation.box === true : pendingPointer?.box === true;
    if (box && points.length > 1) {
      const bounds = boundsForPoints(points);
      place(overlay.marqueeBox, bounds);
      overlay.marqueeBox.style.display = "block";
    }
    overlay.strokeSvg.style.display = points.length > 1 && !box ? "block" : "none";
    drawBoxOutlines(pendingAnnotation ? pendingAnnotation.elements || [] : boxElements);
    overlay.shield.style.display = enabled ? "block" : "none";
  };

  const displaySelectorFor = (element) => {
    if (!element) return null;
    const reference = selectedReferences.find((candidate) => candidate.element === element);
    if (reference?.baseline?.selector) return reference.baseline.selector;
    if (element.id && element.id.length <= maxSelectorValueCharacters) return `#${cssEscape(element.id)}`;
    return classSelector(element) || element.localName || "element";
  };

  const composerState = () => ({
    visible: false,
    mode: interactionMode,
    tag_name: selectedBaseline?.tag_name || (regionReferences.length ? "region" : null),
    selection_count: selectedReferences.length + regionReferences.length,
    selectors: selectedReferences.map((reference) => reference.baseline?.selector).filter(Boolean)
      .concat(addedRegions().map((region) => regionSnapshotFor(region).selector)),
    hovered_selector: displaySelectorFor(hoveredElement),
    can_copy: Boolean(selectedReferences.length && selectedBaseline) || regionReferences.length > 0,
    focused: false,
    annotation_phase: annotationPhase,
  });

  const refreshOverlay = () => {
    if (overlayFrame) cancelAnimationFrame(overlayFrame);
    overlayFrame = 0;
    if (!enabled || captureHidden || measuring) {
      hideOverlay();
      return;
    }
    createOverlay();
    overlay.dock.style.display = "flex";
    if (menuTarget) overlay.menu.style.display = "block";
    refreshDock();
    if (["drawing", "ink_only", "capturing"].includes(annotationPhase)) {
      showAnnotationInkOnly();
      return;
    }
    if (hoveredElement && !hoveredElement.isConnected) hoveredElement = null;
    const selected = resolveSelectedElement();
    refreshSelectedOutlines();
    if (interactionMode === "erase") {
      const rect = eraseRectFor(hoveredSelectionIndex);
      if (!rect) return void hideHoverFeedback();
      overlay.content.style.background = "rgba(229, 83, 75, 0.13)";
      overlay.content.style.outline = "1.5px solid rgb(229, 83, 75)";
      overlay.badge.style.display = "none";
      place(overlay.content, rect);
      return;
    }
    const element = hoveredElement?.isConnected ? hoveredElement : (interactionMode === "select" ? selected : null);
    if (!element) {
      // No hover/active element: hide only the hover feedback. Selection and
      // region outlines must stay visible (a freshly drawn region would
      // otherwise vanish until the next selection forces a refresh).
      hideHoverFeedback();
      return;
    }

    const rect = element.getBoundingClientRect();
    // Cursor-style hover: a single accent veil + outline over the element
    // bounds, tinted with the color this pick would take. The
    // margin/border/padding boxes stay hidden.
    // An already-selected element keeps its own color under the hover veil;
    // only a fresh target previews the next pick's color.
    const existing = selectedReferences.find((reference) => reference.element === element);
    const tint = existing ? selectionColor(existing.colorIndex || 0) : upcomingColor();
    overlay.content.style.background = colorWithAlpha(tint, 0.13);
    overlay.content.style.outline = `1.5px solid ${tint}`;
    overlay.badge.style.background = tint;
    overlay.badge.style.color = contrastingTextColor(tint);
    place(overlay.content, { x: rect.x, y: rect.y, width: rect.width, height: rect.height });
    positionHoverBadge(element, rect, selected);
  };

  const positionHoverBadge = (element, rect, selected) => {
    const flash = badgeFlash && now() < badgeFlashUntil ? badgeFlash : null;
    if (element === selected && !flash) {
      overlay.badge.style.display = "none";
      return;
    }
    const component = pageContextFor(element)?.components?.[0];
    overlay.badge.textContent = flash
      || truncateMiddle(elementLabel(element) + (component ? ` · ${component}` : ""), 64);
    overlay.badge.style.display = "block";
    const badgeRect = overlay.badge.getBoundingClientRect();
    const badgeWidth = badgeRect.width || 120;
    const badgeHeight = badgeRect.height || 24;
    const left = Math.max(8, Math.min(rect.right - badgeWidth, globalThis.innerWidth - badgeWidth - 8));
    overlay.badge.style.left = `${left}px`;
    overlay.badge.style.top = `${rect.y > badgeHeight + 8 ? rect.y - badgeHeight - 5 : rect.y + 5}px`;
  };

  const scheduleOverlayRefresh = () => {
    if (overlayFrame) return;
    overlayFrame = requestAnimationFrame(refreshOverlay);
  };

  const refreshAfterMutation = (emitRecoveredSelection = false, observedMutation = false) => {
    refreshScheduled = false;
    const editsChanged = editStateNeedsEmit;
    editStateNeedsEmit = false;
    let identityChanged = false;
    if (selectionIdentityNeedsRefresh && selectedElement?.isConnected && selectedBaseline) {
      const selectors = selectorsFor(selectedElement);
      if (!selectors.length) {
        restoreAll();
        const index = selectedReferences.indexOf(activeReference);
        if (index >= 0) selectedReferences.splice(index, 1);
        setActiveReference(selectedReferences[selectedReferences.length - 1]);
        hoveredElement = null;
        selectionIdentityNeedsRefresh = false;
        selectionRecoveryAttemptsRemaining = 0;
        cancelSelectionRecovery();
        revision += 1;
        scheduleMutationEmission();
        scheduleOverlayRefresh();
        return;
      }
      identityChanged = selectors[0] !== selectedBaseline.selector
        || selectors.length !== selectedBaseline.selectors.length
        || selectors.some((selector, index) => selector !== selectedBaseline.selectors[index]);
      selectedBaseline = { ...selectedBaseline, selector: selectors[0], selectors };
      updateActiveReference();
    }
    selectionIdentityNeedsRefresh = false;
    const previous = selectedElement;
    const current = resolveSelectedElement(true);
    if (previous && previous !== current) restoreAndForgetElement(previous);
    if (current) {
      applyEditsTo(current);
      selectedIdentity = identityFor(current);
      updateActiveReference();
      selectionRecoveryAttemptsRemaining = 0;
    } else if (previous) {
      selectionRecoveryAttemptsRemaining = maxSelectionRecoveryAttempts;
    }
    if (observedMutation || previous !== current || identityChanged || editsChanged || (emitRecoveredSelection && current)) {
      revision += 1;
      scheduleMutationEmission();
    }
    scheduleOverlayRefresh();
  };

  const scheduleMutationRefresh = () => {
    if (refreshScheduled) return;
    refreshScheduled = true;
    const enqueue = globalThis.queueMicrotask || ((work) => Promise.resolve().then(work));
    enqueue(() => refreshAfterMutation(false, true));
  };

  const cancelSelectionRecovery = () => {
    if (selectionRecoveryFrame) cancelAnimationFrame(selectionRecoveryFrame);
    selectionRecoveryFrame = 0;
  };

  const scheduleSelectionRecovery = () => {
    if (selectionRecoveryFrame || selectionRecoveryAttemptsRemaining <= 0) return;
    if (overlayFrame) cancelAnimationFrame(overlayFrame);
    overlayFrame = 0;
    selectionRecoveryFrame = requestAnimationFrame(() => {
      selectionRecoveryFrame = 0;
      if (!enabled || !selectedBaseline) return;
      selectionRecoveryAttemptsRemaining -= 1;
      refreshAfterMutation(true);
    });
  };

  const nodeContains = (container, candidate) => container === candidate
    || (typeof container?.contains === "function" && container.contains(candidate));

  const directChildOnPath = (ancestor, descendant) => {
    let current = descendant;
    while (current?.parentNode && current.parentNode !== ancestor) current = current.parentNode;
    return current?.parentNode === ancestor ? current : null;
  };

  const mutationCanRestoreSelection = (mutation) => {
    const selectedTag = selectedBaseline?.tag_name;
    if (!selectedTag) return false;
    if (mutation.type === "attributes") {
      return selectorAttributes.has(mutation.attributeName || "")
        && mutation.target?.localName === selectedTag;
    }
    if (mutation.type !== "childList") return false;
    return [...mutation.addedNodes, ...mutation.removedNodes]
      .some((node) => node.nodeType === 1 && node.localName === selectedTag);
  };

  const mutationTouchesSelection = (mutation) => {
    const selected = selectedElement;
    if (!selectedBaseline) return false;
    if (!selected) return mutationCanRestoreSelection(mutation);
    if (mutation.type === "characterData") {
      if (!nodeContains(selected, mutation.target)) return false;
      if (capturePageTextMutation(selected)) editStateNeedsEmit = true;
      return true;
    }
    if (mutation.type === "attributes") {
      if (mutation.target === selected && mutation.attributeName === "style") {
        capturePageStyleMutation(selected);
        return true;
      }
      if (!selectorAttributes.has(mutation.attributeName || "")) return false;
      if (mutation.target === selected || nodeContains(mutation.target, selected)) {
        selectionIdentityNeedsRefresh = true;
        return true;
      }
      return false;
    }
    if (mutation.type !== "childList") return false;
    if (nodeContains(selected, mutation.target)) {
      if (capturePageTextMutation(selected)) editStateNeedsEmit = true;
      return true;
    }
    for (const node of mutation.removedNodes) {
      if (nodeContains(node, selected)) return true;
    }
    const pathChild = directChildOnPath(mutation.target, selected);
    if (!pathChild || pathChild.nodeType !== 1) return false;
    for (const node of [...mutation.addedNodes, ...mutation.removedNodes]) {
      if (node.nodeType === 1 && node.localName === pathChild.localName) {
        selectionIdentityNeedsRefresh = true;
        return true;
      }
    }
    return false;
  };

  const onMutations = (mutations) => {
    if (hoveredElement && mutations.some((mutation) => mutation.type === "childList"
      && Array.from(mutation.removedNodes).some((node) => nodeContains(node, hoveredElement)))) {
      hoveredElement = null;
      scheduleOverlayRefresh();
    }
    if (!selectedElement && selectedBaseline) {
      if (mutations.some(mutationCanRestoreSelection)) scheduleSelectionRecovery();
      return;
    }
    let touchesSelection = false;
    for (const mutation of mutations) {
      if (mutationTouchesSelection(mutation)) touchesSelection = true;
    }
    if (touchesSelection) scheduleMutationRefresh();
  };

  const resetPendingAnnotation = (notifyNative) => {
    const id = pendingAnnotation?.id || pendingPointer?.annotationID || null;
    pendingAnnotation = null;
    boxElements = [];
    pendingPointer = null;
    marqueeActive = false;
    marqueePoints = [];
    annotationPhase = "idle";
    if (overlay) {
      overlay.marqueeBox.style.display = "none";
      overlay.strokeSvg.style.display = "none";
      overlay.strokePath.setAttribute("points", "");
    }
    if (notifyNative && id) {
      try { handler?.postMessage({ type: "annotation_cancelled", id }); } catch (_) {}
    }
    scheduleOverlayRefresh();
    return id;
  };

  const clearSelection = () => {
    resetPendingAnnotation(true);
    draft = null;
    if (!selectedReferences.length && !regionReferences.length) return snapshot();
    restoreAll();
    selectedReferences.length = 0;
    regionReferences.length = 0;
    // colorSequence deliberately keeps counting: elements and regions share
    // one rotation, and a cleared prompt continues from the last used color
    // instead of restarting at blue.
    setActiveReference(null);
    hoveredElement = null;
    hoveredSelectionIndex = null;
    selectionIdentityNeedsRefresh = false;
    selectionRecoveryAttemptsRemaining = 0;
    captureSelectionValid = true;
    cancelSelectionRecovery();
    revision += 1;
    scheduleOverlayRefresh();
    return emit();
  };

  const removeSelectionAt = (index) => {
    // Regions are appended after element selections in snapshots, so indexes
    // past the element count address regionReferences.
    if (Number.isInteger(index) && index >= selectedReferences.length
        && index < selectedReferences.length + regionReferences.length) {
      regionReferences.splice(index - selectedReferences.length, 1);
      hoveredSelectionIndex = null;
      revision += 1;
      scheduleOverlayRefresh();
      return emit();
    }
    if (!Number.isInteger(index) || index < 0 || index >= selectedReferences.length) {
      return snapshot();
    }
    const reference = selectedReferences[index];
    if (reference === activeReference && edits.size) restoreAll();
    selectedReferences.splice(index, 1);
    hoveredSelectionIndex = null;
    if (draft?.reference === reference) {
      draft = null;
      if (overlay) {
        overlay.bubble.removeAttribute("data-open");
        overlay.bubble.style.display = "none";
      }
    }
    if (reference === activeReference) {
      setActiveReference(selectedReferences[selectedReferences.length - 1]);
      selectionIdentityNeedsRefresh = false;
      selectionRecoveryAttemptsRemaining = 0;
      cancelSelectionRecovery();
    }
    revision += 1;
    // At once: the other pins renumber in the same frame the chat's chips do.
    refreshOverlay();
    return emit();
  };

  const selectionIndex = (selection) => {
    if (typeof selection !== "string") return Number(selection);
    const elementIndex = selectedReferences.findIndex(
      (reference) => reference.baseline?.selector === selection,
    );
    if (elementIndex >= 0) return elementIndex;
    const regionIndex = regionReferences.findIndex(
      (region) => regionSnapshotFor(region).selector === selection,
    );
    return regionIndex >= 0 ? selectedReferences.length + regionIndex : -1;
  };

  // `draft`: a new pick starts as a draft (not added, no comment), so the snapshot this sends
  // leaves it out and the chat gets it only on Return.
  const selectElement = (element, stack = false, draft = false) => {
    if (!element || element === overlayHost || overlayHost?.contains(element)) return snapshot();
    annotationPhase = "idle";
    cancelSelectionRecovery();
    cancelMutationEmission();
    const elementIndex = selectedReferences.findIndex((reference) => reference.element === element);
    if (elementIndex === selectedReferences.length - 1 && selectedElement === element && selectedBaseline
        && (stack || selectedReferences.length === 1)) {
      hoveredElement = null;
      scheduleOverlayRefresh();
      return snapshot();
    }
    const validatedBaseline = baselineFor(element);
    if (!validatedBaseline) return snapshot();
    if (edits.size) restoreAll();
    if (!stack) selectedReferences.length = 0;
    let referenceIndex = selectedReferences.findIndex((reference) => reference.element === element);
    if (referenceIndex < 0) {
      referenceIndex = selectedReferences.findIndex(
        (reference) => reference.baseline?.selector === validatedBaseline.selector,
      );
    }
    let reference;
    if (referenceIndex >= 0) {
      [reference] = selectedReferences.splice(referenceIndex, 1);
      reference.element = element;
      reference.baseline = validatedBaseline;
      reference.identity = identityFor(element);
    } else {
      reference = {
        element,
        baseline: validatedBaseline,
        identity: identityFor(element),
        colorIndex: colorSequence++,
        ...(draft ? { added: false, comment: "" } : {}),
      };
    }
    selectedReferences.push(reference);
    setActiveReference(reference);
    selectionIdentityNeedsRefresh = false;
    selectionRecoveryAttemptsRemaining = 0;
    captureSelectionValid = true;
    hoveredElement = null;
    revision += 1;
    scheduleOverlayRefresh();
    return emit();
  };

  // A short name for an element: its tag and its id or first class (`h1#title`, `p.lede`).
  const elementLabel = (element) => {
    const tag = element?.localName || "element";
    if (element?.id && element.id.length <= 40) return `${tag}#${element.id}`;
    const first = typeof element?.className === "string" ? element.className.trim().split(/\s+/)[0] : "";
    return first && first.length <= 40 ? `${tag}.${first}` : tag;
  };

  // Whether a pointer event is over a pick's thread card: it belongs to the card (its reply's text,
  // Resolve), never to picking or to the page.
  const overThread = (event) => Boolean(overlay?.threadCards.some((card) => {
    if (card.style.display === "none") return false;
    const rect = card.getBoundingClientRect();
    return rect.width > 0 && event.clientX >= rect.left && event.clientX <= rect.right
      && event.clientY >= rect.top && event.clientY <= rect.bottom;
  }));

  const bubbleFocused = () => Boolean(draft && overlay && overlay.shadow.activeElement === overlay.field);

  // Whether a pointer event is over the open bubble: it then belongs to the bubble (caret, text
  // selection), never to picking or to the page.
  const overBubble = (event) => {
    if (overThread(event)) return true;
    if (!draft || !overlay || overlay.bubble.style.display === "none") return false;
    const rect = overlay.bubble.getBoundingClientRect();
    return rect.width > 0 && event.clientX >= rect.left && event.clientX <= rect.right
      && event.clientY >= rect.top && event.clientY <= rect.bottom;
  };

  const fitField = () => {
    if (!overlay) return;
    const field = overlay.field;
    field.style.height = "auto";
    field.style.height = `${Math.min(128, Math.max(24, field.scrollHeight || 24))}px`;
  };

  // Opens `reference`'s bubble: a new pick (not added until Return) or an added one to edit.
  const openDraft = (reference, isNew) => {
    createOverlay();
    draft = { reference, isNew };
    const element = referenceElement(reference, false);
    const tint = selectionColor(reference.colorIndex || 0);
    overlay.bubbleNumber.textContent = String(pickNumber(reference));
    overlay.bubbleNumber.style.background = tint;
    overlay.bubbleNumber.style.color = contrastingTextColor(tint);
    if (isRegion(reference)) {
      // A region names what its box holds (`Region · h2, p, ul`), or only its mode.
      const held = (reference.elements || []).map(elementLabel);
      overlay.bubbleWhat.textContent = held.length
        ? `${reference.box ? strings.region : strings.draw} · ${truncateMiddle(held.join(", "), 56)}`
        : (reference.box ? strings.region : strings.draw);
    } else {
      const words = (element?.textContent || "").replace(/\s+/g, " ").trim();
      overlay.bubbleWhat.textContent = words
        ? `${elementLabel(element)} · ${truncateMiddle(words, 56)}`
        : elementLabel(element);
    }
    overlay.field.value = reference.comment || "";
    overlay.field.placeholder = strings.placeholder;
    overlay.field.setAttribute("aria-label", strings.placeholder);
    overlay.bubbleHint.textContent = (isNew ? strings.add : strings.save) + (sendAvailable ? ` · ${strings.send}` : "");
    overlay.bubble.setAttribute("data-mode", isNew ? "create" : "edit");
    overlay.bubbleSubmit.setAttribute("aria-label", strings.addButton);
    overlay.bubbleSubmit.title = strings.addButton;
    overlay.bubbleDelete.setAttribute("aria-label", strings.delete);
    overlay.bubbleDelete.title = strings.delete;
    overlay.bubbleCancel.textContent = strings.cancel;
    overlay.bubbleSave.textContent = strings.saveButton;
    overlay.bubble.removeAttribute("data-open");
    // Restart the enter animation for each bubble, also when it moves from one pick to the next.
    void overlay.bubble.offsetWidth;
    overlay.bubble.setAttribute("data-open", "");
    hoveredElement = null;
    refreshOverlay();
    fitField();
    try { overlay.field.focus({ preventScroll: true }); } catch (_) { overlay.field.focus(); }
    const end = overlay.field.value.length;
    try { overlay.field.setSelectionRange(end, end); } catch (_) {}
  };

  // Closes the open bubble. `keep`: the pick is added (or its edit saved) with the typed comment;
  // otherwise a new pick is dropped and an added one keeps its old comment.
  const finishDraft = (keep) => {
    if (!draft || !overlay) return snapshot();
    const { reference, isNew } = draft;
    const comment = bounded(overlay.field.value.trim(), maxCommentCharacters);
    draft = null;
    overlay.bubble.removeAttribute("data-open");
    overlay.bubble.style.display = "none";
    try { overlay.field.blur(); } catch (_) {}
    if (keep) {
      reference.comment = comment;
      reference.added = true;
    } else if (isNew && isRegion(reference)) {
      regionReferences.splice(regionReferences.indexOf(reference), 1);
      hoveredSelectionIndex = null;
      revision += 1;
      refreshOverlay();
      return emit();
    } else if (isNew) {
      const index = selectedReferences.indexOf(reference);
      if (index >= 0) return removeSelectionAt(index);
    } else {
      refreshOverlay();
      return snapshot();
    }
    revision += 1;
    refreshOverlay();
    return emit();
  };

  // A click on `element`: it first settles the open bubble (a typed comment, or an edit, is kept;
  // an empty new pick is dropped), then opens the bubble for the element: its own when it is
  // already a pick, else a new pick's.
  const pickElement = (element) => {
    if (!element || element === overlayHost || overlayHost?.contains(element)) return snapshot();
    if (draft) {
      if (referenceElement(draft.reference, false) === element) {
        try { overlay.field.focus({ preventScroll: true }); } catch (_) {}
        return snapshot();
      }
      finishDraft(!draft.isNew || overlay.field.value.trim().length > 0);
    }
    const existing = selectedReferences.find((reference) => reference.element === element && reference.added !== false);
    if (existing) {
      openDraft(existing, false);
      return snapshot();
    }
    const before = selectedReferences.length;
    selectElement(element, true, true);
    const reference = selectedReferences[selectedReferences.length - 1];
    if (!reference || reference.element !== element) return snapshot();
    if (selectedReferences.length > before) {
      reference.added = false;
      reference.comment = "";
    }
    openDraft(reference, reference.added === false);
    return snapshot();
  };

  // Keys while the bubble has focus: Return adds, Shift-Return is a new line, Escape cancels,
  // Delete on an emptied comment removes an added pick. None reaches the page.
  const onBubbleKey = (event) => {
    event.stopImmediatePropagation();
    const composing = event.isComposing || event.keyCode === 229;
    if (event.key === "Enter" && (event.metaKey || event.ctrlKey) && !event.shiftKey && !composing) {
      // Command-Return: adds the pick, then asks the app to send it to the agent as a thread. Only a
      // real key sends; without threads it adds the pick as Return does.
      event.preventDefault();
      const reference = draft.reference;
      finishDraft(true);
      const selector = reference.baseline?.selector;
      if (sendAvailable && event.isTrusted && selector && reference.added) {
        try { handler?.postMessage({ type: "send_requested", selector }); } catch (_) {}
      } else if (event.isTrusted) {
        // Without threads, Command-Return keeps this comment and sends every pick (Send).
        sendAll();
      }
    } else if (event.key === "Enter" && !event.shiftKey && !composing) {
      event.preventDefault();
      finishDraft(true);
    } else if (event.key === "Escape" && !composing) {
      event.preventDefault();
      finishDraft(false);
    } else if ((event.key === "Backspace" || event.key === "Delete") && !draft.isNew && overlay.field.value === "") {
      event.preventDefault();
      removeDraftPick();
    }
  };

  // Delete in an added pick's editor (or Delete on its emptied comment): the pick leaves the page,
  // and its annotation the chat.
  const removeDraftPick = () => {
    if (!draft || !overlay) return;
    const region = isRegion(draft.reference) ? draft.reference : null;
    const index = selectedReferences.indexOf(draft.reference);
    draft = null;
    overlay.bubble.removeAttribute("data-open");
    overlay.bubble.style.display = "none";
    if (region) {
      regionReferences.splice(regionReferences.indexOf(region), 1);
      revision += 1;
      emit();
    } else if (index >= 0) removeSelectionAt(index);
    refreshOverlay();
  };

  // Text events from the bubble stop at the document: the page never sees what is typed in it.
  const onBubbleText = (event) => {
    if (!enabled || !bubbleFocused()) return;
    event.stopImmediatePropagation();
    if (event.type === "input") fitField();
  };

  const onPointerMove = (event) => {
    if (!enabled || captureHidden || measuring || pendingAnnotation) return;
    if (menuTarget) return;
    if (overChrome(event)) {
      if (hoveredElement) {
        hoveredElement = null;
        scheduleOverlayRefresh();
      }
      return;
    }
    event.preventDefault();
    event.stopPropagation();
    event.stopImmediatePropagation();
    // The composer region is pointer-dead for the page: no hover, and the
    // shield must not advertise its crosshair there (WebKit derives the
    // cursor from the hovered element's CSS even under native overlays).
    const insideComposer = composerFrame
      && event.clientX >= composerFrame.x && event.clientX <= composerFrame.x + composerFrame.width
      && event.clientY >= composerFrame.y && event.clientY <= composerFrame.y + composerFrame.height;
    if (overlay) {
      overlay.shield.style.cursor = insideComposer ? "default" : "crosshair";
    }
    if (insideComposer) {
      if (hoveredElement) {
        hoveredElement = null;
        scheduleOverlayRefresh();
      }
      return;
    }
    if (pendingPointer) {
      const dx = event.clientX - pendingPointer.x;
      const dy = event.clientY - pendingPointer.y;
      if (marqueeActive || Math.hypot(dx, dy) > marqueeThresholdPixels) {
        if (!marqueeActive) {
          if (!pendingPointer.annotationID) {
            pendingPointer.annotationID = String(++annotationSequence);
            annotationPhase = "drawing";
            try {
              handler?.postMessage({ type: "annotation_drawing", id: pendingPointer.annotationID });
            } catch (_) {}
          }
          marqueePoints = [{ x: pendingPointer.x, y: pendingPointer.y }];
        }
        marqueeActive = true;
        hoveredElement = null;
        hoverTrail = [];
        // A box (Select's drag, Region) is drawn as its outline; Draw keeps every point of the stroke.
        marqueePoints = pendingPointer.box
          ? boxPoints(pendingPointer, { x: event.clientX, y: event.clientY })
          : [...marqueePoints, { x: event.clientX, y: event.clientY }];
        if (pendingPointer.box) boxElements = elementsInBox(boxOf(marqueePoints));
        updateMarqueeBox();
        return;
      }
    }
    if (interactionMode === "erase") {
      const index = eraseIndexAt(event.clientX, event.clientY);
      if (index !== hoveredSelectionIndex) {
        hoveredSelectionIndex = index;
        scheduleOverlayRefresh();
      }
      return;
    }
    if (interactionMode !== "select") {
      if (hoveredElement) {
        hoveredElement = null;
        scheduleOverlayRefresh();
      }
      return;
    }
    const candidate = elementUnderPoint(event.clientX, event.clientY);
    if (!candidate) return;
    if (hoverTrail.length) {
      if (hoverTrail[0].isConnected && hoverTrail[0].contains(candidate)) return;
      hoverTrail = [];
    }
    if (candidate === hoveredElement) return;
    hoveredElement = candidate;
    scheduleOverlayRefresh();
  };

  // The captured region is the bounding box of the whole freehand stroke,
  // not just its endpoints, so circling or scribbling over an area crops it.
  const boundsForPoints = (points) => {
    let minX = Infinity; let minY = Infinity; let maxX = -Infinity; let maxY = -Infinity;
    for (const point of points) {
      minX = Math.min(minX, point.x);
      minY = Math.min(minY, point.y);
      maxX = Math.max(maxX, point.x);
      maxY = Math.max(maxY, point.y);
    }
    if (!Number.isFinite(minX)) return { x: 0, y: 0, width: 0, height: 0 };
    return { x: minX, y: minY, width: maxX - minX, height: maxY - minY };
  };

  const marqueeBounds = () => boundsForPoints(marqueePoints);

  const annotationCaptureDescriptor = (id) => {
    if (!pendingAnnotation || pendingAnnotation.id !== String(id || "")) return null;
    // The native capture checks the window's scroll; inner scrollers only move the stroke.
    const scrollX = globalThis.scrollX || 0;
    const scrollY = globalThis.scrollY || 0;
    const viewportPoints = annotationInkPoints();
    return {
      id: pendingAnnotation.id,
      stroke_bounds: boundsForPoints(viewportPoints),
      viewport: { width: globalThis.innerWidth || 0, height: globalThis.innerHeight || 0 },
      scroll_x: scrollX,
      scroll_y: scrollY,
    };
  };

  const updateMarqueeBox = () => {
    createOverlay();
    if (!overlay) return;
    const tint = upcomingColor();
    overlay.marqueeBox.style.border = `1.5px dashed ${colorWithAlpha(tint, 0.85)}`;
    overlay.marqueeBox.style.background = colorWithAlpha(tint, 0.07);
    overlay.strokePath.setAttribute("stroke", tint);
    overlay.marqueeBox.style.display = "none";
    overlay.strokePath.setAttribute(
      "points",
      marqueePoints.map((point) => `${point.x},${point.y}`).join(" "),
    );
    overlay.strokeSvg.style.display = "block";
    hideHoverFeedback();
    showAnnotationInkOnly();
  };

  const hideHoverFeedback = () => {
    if (!overlay) return;
    overlay.content.style.display = "none";
    overlay.badge.style.display = "none";
  };

  const onPointerLeave = () => {
    if (!enabled || captureHidden || measuring || !hoveredElement) return;
    hoveredElement = null;
    scheduleOverlayRefresh();
  };

  const now = () => globalThis.performance?.now?.() || Date.now();

  // The elements a box (viewport `{left, top, right, bottom}`) holds whole, by their box or by what
  // they show (`inkRect`): the outermost ones, so a held list stands for its items; visible, not
  // empty layers, at most `maxRegionElements`. A subtree that does not meet the box is skipped.
  const elementsInBox = (box) => {
    const found = [];
    const visit = (element) => {
      if (found.length >= maxRegionElements || element === overlayHost) return;
      const rect = element.getBoundingClientRect();
      const sized = rect.width > 0 && rect.height > 0;
      if (sized && (rect.right < box.left || rect.left > box.right || rect.bottom < box.top || rect.top > box.bottom)) return;
      const holds = (part) => part.left >= box.left - 1 && part.right <= box.right + 1
        && part.top >= box.top - 1 && part.bottom <= box.bottom + 1;
      // A box that misses the element's own box can still hold all it shows.
      const whole = sized && (holds(rect) || (shownElement(element) && (() => {
        const ink = inkRect(element);
        return Boolean(ink) && holds(ink);
      })()));
      if (whole && shownElement(element) && (element.children.length || !paintsNothing(element))) {
        found.push(element);
        return;
      }
      for (const child of element.children) visit(child);
    };
    for (const child of document.body?.children || []) visit(child);
    return found;
  };

  const boxOf = (points) => {
    const bounds = boundsForPoints(points);
    return { left: bounds.x, top: bounds.y, right: bounds.x + bounds.width, bottom: bounds.y + bounds.height };
  };

  // The elements a box being dragged selects, outlined as it grows (Lucas, 2026-12-04: "selection is
  // still not working for region (nothing shows as selected)").
  let boxElements = [];

  // Outlines every element `elements` holds (a dragged box's, each region's), in the pick's blue.
  const drawBoxOutlines = (elements) => {
    if (!overlay) return;
    const shown = elements.filter((element) => element?.isConnected);
    while (overlay.boxOutlines.length < shown.length) {
      const outline = selectedOutline();
      outline.style.background = "rgba(10, 132, 255, 0.08)";
      overlay.boxOutlines.push(outline);
      overlay.selectionLayer.append(outline);
    }
    overlay.boxOutlines.forEach((outline, index) => {
      const element = shown[index];
      if (!element) return void (outline.style.display = "none");
      const rect = inkRect(element) || element.getBoundingClientRect();
      const pad = 3;
      place(outline, { x: rect.x - pad, y: rect.y - pad, width: rect.width + pad * 2, height: rect.height + pad * 2 });
    });
  };

  const insideRect = (rect, x, y) => Boolean(rect && rect.width > 0
    && x >= rect.left && x <= rect.right && y >= rect.top && y <= rect.bottom);

  // Whether a pointer event is over cmux's own controls (the bubble, a thread card, the dock, the
  // menu): it belongs to them, never to picking or to the page.
  const overChrome = (event) => {
    if (overBubble(event)) return true;
    if (!overlay) return false;
    if (insideRect(overlay.dock.getBoundingClientRect(), event.clientX, event.clientY)) return true;
    if (targetMenuOpen() && insideRect(overlay.targetMenu.getBoundingClientRect(), event.clientX, event.clientY)) return true;
    return Boolean(menuTarget) && insideRect(overlay.menu.getBoundingClientRect(), event.clientX, event.clientY);
  };

  // A box dragged from `start` to `end`, as the closed outline its ink draws.
  const boxPoints = (start, end) => [
    { x: start.x, y: start.y }, { x: end.x, y: start.y }, { x: end.x, y: end.y }, { x: start.x, y: end.y },
    { x: start.x, y: start.y },
  ];

  // The pick Erase takes at a point, as its snapshot index (regions after elements): a pin first,
  // then a region, then a picked element; -1 for none.
  const eraseIndexAt = (x, y) => {
    if (!overlay) return -1;
    for (let index = selectedReferences.length - 1; index >= 0; index -= 1) {
      const pin = overlay.pins[index];
      if (pin && pin.style.display !== "none" && insideRect(pin.getBoundingClientRect(), x, y)) return index;
    }
    for (let index = regionReferences.length - 1; index >= 0; index -= 1) {
      const region = regionReferences[index];
      const origin = regionOrigin(region);
      const rect = { left: origin.x, top: origin.y, width: region.width, height: region.height };
      rect.right = rect.left + rect.width;
      rect.bottom = rect.top + rect.height;
      if (insideRect(rect, x, y)) return selectedReferences.length + index;
    }
    for (let index = selectedReferences.length - 1; index >= 0; index -= 1) {
      const element = referenceElement(selectedReferences[index], false);
      if (element && insideRect(element.getBoundingClientRect(), x, y)) return index;
    }
    return -1;
  };

  // The viewport rect Erase outlines for the pick at snapshot `index`; nil for none.
  const eraseRectFor = (index) => {
    if (!Number.isInteger(index) || index < 0) return null;
    if (index < selectedReferences.length) {
      const rect = referenceElement(selectedReferences[index], false)?.getBoundingClientRect();
      return rect ? { x: rect.x, y: rect.y, width: rect.width, height: rect.height } : null;
    }
    const region = regionReferences[index - selectedReferences.length];
    return region ? {
      ...regionOrigin(region),
      width: region.width, height: region.height,
    } : null;
  };

  const setInteractionMode = (value) => {
    const mode = interactionModes.includes(value) ? value : "select";
    if (mode === interactionMode) return;
    resetPendingAnnotation(true);
    closeMenu();
    if (draft) finishDraft(!draft.isNew || overlay.field.value.trim().length > 0);
    interactionMode = mode;
    pendingPointer = null;
    marqueeActive = false;
    marqueePoints = [];
    hoveredElement = null;
    hoverTrail = [];
    hoveredSelectionIndex = null;
    if (overlay) {
      overlay.marqueeBox.style.display = "none";
      overlay.strokeSvg.style.display = "none";
      overlay.strokePath.setAttribute("points", "");
    }
    refreshDock();
    scheduleOverlayRefresh();
  };

  // What Copy puts on the clipboard: the element's name, selector, components and source, then its
  // markup (bounded and redacted as the chat's card); Copy HTML only the markup; Copy Selector the selector.
  const copyText = (element, kind) => {
    const selector = selectorsFor(element)[0] || element.localName;
    if (kind === "selector") return selector;
    const snippet = boundedSnippet(element);
    if (kind === "html") return snippet;
    const context = pageContextFor(element);
    const lines = [`${elementLabel(element)} (${selector})`];
    if (context?.components?.length) lines.push(`in ${context.components.join(" < ")}`);
    if (context?.sourceLocation) lines.push(`at ${context.sourceLocation.file}:${context.sourceLocation.line}`);
    return `${lines.join("\n")}\n\n${snippet}`;
  };

  const writeClipboard = async (text) => {
    try {
      await navigator.clipboard.writeText(text);
      return true;
    } catch (_) {}
    if (!overlay) return false;
    const field = document.createElement("textarea");
    field.value = text;
    Object.assign(field.style, { position: "fixed", left: "-9999px", top: "0", opacity: "0" });
    overlay.shadow.append(field);
    field.select();
    let copied = false;
    try { copied = document.execCommand("copy"); } catch (_) {}
    field.remove();
    return copied;
  };

  // "Copied" on `element`'s badge for a moment.
  const flashCopied = (element) => {
    if (element?.isConnected) hoveredElement = element;
    badgeFlash = strings.copied;
    badgeFlashUntil = now() + 900;
    refreshOverlay();
    setTimeout(() => {
      if (now() >= badgeFlashUntil) badgeFlash = null;
      scheduleOverlayRefresh();
    }, 920);
  };

  const copyElement = (element, kind) => {
    void writeClipboard(copyText(element, kind)).then((copied) => {
      if (copied) flashCopied(element);
    });
  };

  // Copy Picture (P): cmux cuts `rect` (viewport points) from its own capture of the page as shown,
  // frames it on a backdrop and puts it on the clipboard (BrowserPagePicture), then calls
  // `pictureCopied`. A box: its element's boxes; Region mode: the last area drawn; Shift-P: the page.
  let pictureElement = null;
  const requestPicture = (rect, element) => {
    const width = globalThis.innerWidth || 0, height = globalThis.innerHeight || 0;
    const x = Math.max(0, rect.x), y = Math.max(0, rect.y);
    const w = Math.min(width, rect.x + rect.width) - x, h = Math.min(height, rect.y + rect.height) - y;
    if (!(w >= 1 && h >= 1)) return false;
    pictureElement = element || null;
    try { handler?.postMessage({ type: "picture", x, y, width: w, height: h, viewport: width }); } catch (_) { return false; }
    return true;
  };
  const elementRect = (element) => {
    const rects = [...element.getClientRects()].filter((rect) => rect.width > 0 && rect.height > 0);
    if (!rects.length) return element.getBoundingClientRect();
    const left = Math.min(...rects.map((r) => r.left)), top = Math.min(...rects.map((r) => r.top));
    return { x: left, y: top, width: Math.max(...rects.map((r) => r.right)) - left, height: Math.max(...rects.map((r) => r.bottom)) - top };
  };
  const pictureOfElement = (element) => requestPicture(elementRect(element), element);
  const pictureOfPage = () => requestPicture({ x: 0, y: 0, width: globalThis.innerWidth || 0, height: globalThis.innerHeight || 0 }, null);
  const pictureOfLastRegion = () => {
    const region = addedRegions().at(-1) || regionReferences.at(-1);
    return region ? requestPicture(regionSnapshotFor(region).bounds, null) : false;
  };

  // Right click in Select: react-grab's menu for the element there (Comment, Copy, Copy HTML, Copy
  // Selector, Select Parent). The page's own menu never opens while design mode is on.
  const onContextMenu = (event) => {
    if (!enabled || captureHidden || measuring) return;
    if (overChrome(event)) {
      event.preventDefault();
      return;
    }
    event.preventDefault();
    event.stopPropagation();
    event.stopImmediatePropagation();
    if (draft || pendingAnnotation || interactionMode !== "select") return;
    const target = targetAt(event.clientX, event.clientY);
    if (!target) return;
    hoveredElement = target;
    openMenu(target, event.clientX, event.clientY);
  };

  const openMenu = (element, x, y) => {
    createOverlay();
    menuTarget = element;
    const component = pageContextFor(element)?.components?.[0];
    overlay.menuHead.textContent = truncateMiddle(elementLabel(element) + (component ? ` · ${component}` : ""), 48);
    for (const [action, button] of overlay.menuButtons) {
      button.firstChild.textContent = {
        comment: strings.comment, copy: strings.copy, html: strings.copyHTML, selector: strings.copySelector,
        parent: strings.selectParent, picture: strings.picture,
      }[action];
    }
    overlay.menu.style.display = "block";
    overlay.menu.removeAttribute("data-open");
    void overlay.menu.offsetWidth;
    overlay.menu.setAttribute("data-open", "");
    const rect = overlay.menu.getBoundingClientRect();
    const left = Math.max(8, Math.min(x, (globalThis.innerWidth || 0) - rect.width - 8));
    const top = Math.max(8, Math.min(y, (globalThis.innerHeight || 0) - rect.height - 8));
    overlay.menu.style.left = `${left}px`;
    overlay.menu.style.top = `${top}px`;
    overlay.menu.style.setProperty("--origin", `${x <= left + 1 ? "left" : "right"} ${y <= top + 1 ? "top" : "bottom"}`);
    scheduleOverlayRefresh();
  };

  const closeMenu = () => {
    if (!menuTarget) return;
    menuTarget = null;
    if (overlay) {
      overlay.menu.removeAttribute("data-open");
      overlay.menu.style.display = "none";
    }
  };

  const runMenuAction = (action) => {
    const element = menuTarget;
    closeMenu();
    if (!element?.isConnected) return;
    if (action === "comment") return void pickElement(element);
    if (action === "picture") return void pictureOfElement(element);
    if (action === "parent") {
      hoveredElement = element;
      hoverTrail = hoverTrail.length && hoverTrail[0].contains(element) ? hoverTrail : [];
      walkHover(true);
      return;
    }
    copyElement(element, action);
  };

  // Takes the app's list (`setSendTargets`): the same list again changes nothing, so nothing redraws.
  const applySendTargets = (value) => {
    const list = Array.isArray(value?.targets) ? value.targets : [];
    const next = list
      .filter((target) => target && typeof target.id === "string" && target.id)
      .slice(0, 24)
      .map((target) => ({
        id: target.id,
        name: truncateMiddle(String(target.name || ""), 48),
        kind: ["chat", "terminal", "chief"].includes(target.kind) ? target.kind : "chat",
      }));
    const fallback = typeof value?.default === "string" ? value.default : null;
    if (fallback === sendDefault && JSON.stringify(next) === JSON.stringify(sendTargets)) return sendTargets.length;
    sendTargets = next;
    sendDefault = fallback;
    if (sendTarget && !sendTargets.some((target) => target.id === sendTarget)) sendTarget = null;
    refreshDock();
    renderTargetMenu();
    return sendTargets.length;
  };

  // ---- Send ----

  // Where Send goes now: the target picked from the menu while the app still lists it, else the default.
  const currentTarget = () =>
    sendTargets.find((target) => target.id === sendTarget) || sendTargets.find((target) => target.id === sendDefault) || null;

  // Sends every added pick (a region too) to the current target: an open bubble keeps its comment
  // first. The app delivers and answers `sendFinished`; the picks leave the page only then. Only a
  // pane the person picked is named: the app refuses it when it is gone, else uses its default.
  const sendAll = () => {
    if (draft) finishDraft(true);
    closeTargetMenu();
    if (!addedReferences().length && !addedRegions().length) return;
    const picked = sendTargets.find((target) => target.id === sendTarget);
    try { handler?.postMessage({ type: "send_all", target: picked ? picked.id : null }); } catch (_) {}
  };

  const targetMenuOpen = () => Boolean(overlay) && overlay.targetMenu.style.display === "block";

  // The caret's menu: the targets, the current one checked, the default tagged, Chief last after a
  // line. It opens over the dock, or under it when the dock is in the top half.
  const openTargetMenu = (fromKeyboard) => {
    createOverlay();
    // The list was asked for when the pointer came to the dock; only a menu with none asks now.
    if (!sendTargets.length) askTargets();
    overlay.targetMenu.style.display = "block";
    overlay.targetMenu.removeAttribute("data-open");
    void overlay.targetMenu.offsetWidth;
    overlay.targetMenu.setAttribute("data-open", "");
    overlay.dockCaret.setAttribute("aria-expanded", "true");
    overlay.dock.setAttribute("data-menu", "");
    renderTargetMenu();
    const current = currentTarget();
    setTargetActive(fromKeyboard && current ? sendTargets.indexOf(current) : -1);
  };

  const closeTargetMenu = () => {
    if (!targetMenuOpen()) return;
    overlay.targetMenu.removeAttribute("data-open");
    overlay.targetMenu.style.display = "none";
    overlay.dockCaret.setAttribute("aria-expanded", "false");
    overlay.dock.removeAttribute("data-menu");
    targetActive = -1;
    if (pendingTargets) {
      const next = pendingTargets;
      pendingTargets = null;
      applySendTargets(next);
    }
  };

  const renderTargetMenu = () => {
    if (!targetMenuOpen()) return;
    const menu = overlay.targetMenu;
    menu.textContent = "";
    const head = document.createElement("div");
    head.className = "menu-head";
    head.textContent = strings.sendTo;
    menu.append(head);
    const current = currentTarget();
    sendTargets.forEach((target, index) => {
      const row = document.createElement("button");
      row.type = "button";
      row.setAttribute("role", "menuitemradio");
      row.setAttribute("aria-checked", String(target === current));
      row.dataset.index = String(index);
      const part = (className, value, html) => {
        const span = document.createElement("span");
        span.className = className;
        if (html) span.innerHTML = value; else span.textContent = value;
        row.append(span);
      };
      // Lucas, 2026-12-06: the tab's name close to its icon, the check at the right, nothing else there.
      part("ico", overlay.dockIcons[target.kind] || overlay.dockIcons.chat, true);
      part("name", target.name || "");
      part("check", target === current ? overlay.dockIcons.check : "", true);
      row.addEventListener("pointerdown", (event) => { event.preventDefault(); event.stopPropagation(); });
      row.addEventListener("pointerenter", () => setTargetActive(index));
      row.addEventListener("click", (event) => {
        event.preventDefault();
        event.stopPropagation();
        chooseTarget(index);
      });
      menu.append(row);
    });
    placeTargetMenu();
  };

  const placeTargetMenu = () => {
    const menu = overlay.targetMenu;
    const caret = overlay.dockCaret.getBoundingClientRect();
    const rect = menu.getBoundingClientRect();
    const below = overlay.dock.hasAttribute("data-below");
    const left = Math.max(8, Math.min(caret.right + 4 - rect.width, (globalThis.innerWidth || 0) - rect.width - 8));
    const top = below ? caret.bottom + 10 : caret.top - rect.height - 10;
    menu.style.left = `${left}px`;
    menu.style.top = `${Math.max(8, top)}px`;
    menu.style.setProperty("--origin", `right ${below ? "top" : "bottom"}`);
  };

  const setTargetActive = (index) => {
    targetActive = index;
    for (const row of overlay.targetMenu.querySelectorAll("button")) {
      row.toggleAttribute("data-active", Number(row.dataset.index) === index);
    }
  };

  const chooseTarget = (index) => {
    const target = sendTargets[index];
    if (!target) return;
    sendTarget = target.id === sendDefault ? null : target.id;
    closeTargetMenu();
    refreshDock();
  };

  // Send's keys: Command-Return sends, Option-Return opens the menu; in the menu ↑ ↓ move, Return or
  // a digit picks, Escape closes. Only a real key counts: a page's own key events never send or pick.
  // True when the key was Send's.
  const onSendKey = (event) => {
    const composing = event.isComposing || event.keyCode === 229;
    if (composing || !event.isTrusted) return false;
    if (targetMenuOpen()) {
      const count = sendTargets.length;
      if (event.key === "ArrowDown" || event.key === "ArrowUp") {
        if (!count) return true;
        const step = event.key === "ArrowDown" ? 1 : count - 1;
        setTargetActive(targetActive < 0 ? (event.key === "ArrowDown" ? 0 : count - 1) : (targetActive + step) % count);
        return true;
      }
      if (event.key === "Enter" && !event.metaKey && !event.altKey) {
        if (targetActive >= 0) chooseTarget(targetActive); else closeTargetMenu();
        return true;
      }
      if (/^[1-9]$/.test(event.key) && Number(event.key) <= count) return chooseTarget(Number(event.key) - 1), true;
      if (event.key === "Escape") return closeTargetMenu(), true;
    }
    if (event.key !== "Enter" || event.shiftKey || editableTarget()) return false;
    if ((event.metaKey || event.ctrlKey) && !event.altKey) return sendAll(), true;
    if (event.altKey && !event.metaKey && !event.ctrlKey) {
      if (targetMenuOpen()) closeTargetMenu(); else openTargetMenu(true);
      return true;
    }
    return false;
  };

  // ---- The dock's place ----

  // Puts the dock at `dockPosition` (kept inside the viewport), or back at its home; `data-below`
  // says it is in the top half, so its tips and menu open under it.
  const placeDock = () => {
    if (!overlay) return;
    const dock = overlay.dock;
    if (!dockPosition) {
      dock.removeAttribute("data-moved");
      dock.removeAttribute("data-below");
      dock.style.left = "";
      dock.style.top = "";
      return;
    }
    const width = dock.offsetWidth, height = dock.offsetHeight;
    const x = Math.max(8, Math.min(dockPosition.x, (globalThis.innerWidth || 0) - width - 8));
    const y = Math.max(8, Math.min(dockPosition.y, (globalThis.innerHeight || 0) - height - 8));
    dock.setAttribute("data-moved", "");
    dock.style.left = `${x}px`;
    dock.style.top = `${y}px`;
    const below = y + height / 2 < (globalThis.innerHeight || 0) / 2;
    dock.toggleAttribute("data-below", below);
    overlay.dockCaret.firstChild.outerHTML = below ? overlay.dockIcons.caretDown : overlay.dockIcons.caretUp;
  };

  const startDockDrag = (event) => {
    if (event.button !== 0 || !overlay) return;
    event.preventDefault();
    event.stopPropagation();
    closeTargetMenu();
    const dock = overlay.dock, grip = overlay.dockGrip;
    const rect = dock.getBoundingClientRect();
    const offset = { x: event.clientX - rect.left, y: event.clientY - rect.top };
    try { grip.setPointerCapture(event.pointerId); } catch (_) {}
    dock.setAttribute("data-dragging", "");
    const move = (next) => {
      next.preventDefault();
      next.stopPropagation();
      dockPosition = { x: next.clientX - offset.x, y: next.clientY - offset.y };
      placeDock();
    };
    const end = () => {
      dock.removeAttribute("data-dragging");
      grip.removeEventListener("pointermove", move);
      grip.removeEventListener("pointerup", end);
      grip.removeEventListener("pointercancel", end);
    };
    grip.addEventListener("pointermove", move);
    grip.addEventListener("pointerup", end);
    grip.addEventListener("pointercancel", end);
  };

  // The dock: its mode buttons pressed for `interactionMode`, the blue slide under the pressed one,
  // and the count of picks the chat has.
  const refreshDock = () => {
    if (!overlay) return;
    for (const [mode, button] of overlay.dockButtons) {
      const pressed = mode === interactionMode;
      button.setAttribute("aria-pressed", String(pressed));
      if (pressed) overlay.dockSlide.style.transform = `translateX(${button.offsetLeft}px)`;
    }
    const labels = { select: strings.select, region: strings.region, draw: strings.draw, erase: strings.erase };
    for (const [mode, button] of overlay.dockButtons) {
      button.setAttribute("aria-label", labels[mode]);
      button.querySelector(".tip-text").textContent = labels[mode];
    }
    overlay.dockMeasure.setAttribute("aria-label", strings.measure);
    overlay.dockMeasure.querySelector(".tip-text").textContent = strings.measure;
    overlay.dockClose.setAttribute("aria-label", strings.done);
    overlay.dockClose.querySelector(".tip-text").textContent = strings.done;
    const count = addedReferences().length + addedRegions().length;
    overlay.dockCount.textContent = countLabel(count);
    overlay.dockCount.toggleAttribute("data-zero", count === 0);
    overlay.dockSendGroup.toggleAttribute("data-off", count === 0);
    overlay.dockSend.firstChild.textContent = strings.sendButton;
    const target = currentTarget();
    const sendTip = target ? `${strings.sendTo} ${target.name}` : strings.sendButton;
    overlay.dockSend.setAttribute("aria-label", sendTip);
    overlay.dockSend.querySelector(".tip-text").textContent = sendTip;
    overlay.dockCaret.setAttribute("aria-label", strings.sendTo);
    overlay.dockCaret.querySelector(".tip-text").textContent = strings.sendTo;
    overlay.dockGrip.setAttribute("aria-label", strings.move);
    overlay.dockGrip.title = strings.move;
    if (dockPosition) placeDock();
    overlay.shield.style.cursor = interactionMode === "select" ? "default" : interactionMode === "erase" ? "pointer" : "crosshair";
  };

  // The dock's ruler and M: cmux puts Measure over the page (BrowserMeasureScript), then `setMeasuring`.
  const requestMeasure = () => {
    try { handler?.postMessage({ type: "measure_requested" }); } catch (_) {}
  };

  const pointInBoxes = (element, x, y) => {
    for (const rect of element.getClientRects()) {
      if (x >= rect.left && x <= rect.right && y >= rect.top && y <= rect.bottom) return true;
    }
    return false;
  };

  const shownElement = (element) => {
    const style = getComputedStyle(element);
    return style.display !== "none" && style.visibility === "visible" && style.opacity !== "0";
  };

  const transparentColor = (value) => !value || value === "transparent" || /^rgba\(.*,\s*0\)$/.test(value);
  const noneValue = (value) => !value || value === "none";
  const replacedElements = new Set(["img", "svg", "video", "canvas", "picture", "iframe", "input", "textarea",
    "select", "button", "object", "embed"]);

  // An element that draws nothing of its own: no text, no fill, no border, no shadow, not media.
  // A transparent layer over the page (a full-screen wrapper, a click catcher) is no pick.
  const paintsNothing = (element) => {
    for (const node of element.childNodes) {
      if (node.nodeType === Node.TEXT_NODE && node.nodeValue.trim()) return false;
    }
    return !drawsBox(element);
  };

  // An element whose own box shows: media, a fill, a border or a shadow.
  const drawsBox = (element) => {
    if (replacedElements.has(element.localName)) return true;
    const style = getComputedStyle(element);
    return !(transparentColor(style.backgroundColor) && noneValue(style.backgroundImage) && noneValue(style.boxShadow)
      && !(parseFloat(style.borderTopWidth) || parseFloat(style.borderRightWidth)
        || parseFloat(style.borderBottomWidth) || parseFloat(style.borderLeftWidth)));
  };

  // What an element shows on screen, in viewport coordinates: its box when the box draws, else the
  // union of its text and its children's ink. A full-width row of short text is as wide as its text,
  // so a box drawn around the text holds the row. Null when it shows nothing.
  const inkRect = (element, depth = 0) => {
    const rect = element.getBoundingClientRect();
    if (!(rect.width > 0 && rect.height > 0) && !element.children.length) return null;
    if (depth > 6 || drawsBox(element)) return rect.width > 0 && rect.height > 0 ? rect : null;
    let left = Infinity, top = Infinity, right = -Infinity, bottom = -Infinity;
    const add = (part) => {
      if (!part || !(part.width > 0 && part.height > 0)) return;
      left = Math.min(left, part.left); top = Math.min(top, part.top);
      right = Math.max(right, part.right); bottom = Math.max(bottom, part.bottom);
    };
    for (const node of element.childNodes) {
      if (node.nodeType === Node.TEXT_NODE) {
        if (!node.nodeValue.trim()) continue;
        const range = document.createRange();
        range.selectNodeContents(node);
        add(typeof range.getBoundingClientRect === "function" ? range.getBoundingClientRect() : rect);
      } else if (node.nodeType === Node.ELEMENT_NODE && node !== overlayHost && shownElement(node)) {
        add(inkRect(node, depth + 1));
      }
    }
    return left === Infinity ? null : { left, top, right, bottom, x: left, y: top, width: right - left, height: bottom - top };
  };

  // The deepest element under the point inside `element`: children the page's hit test skips
  // (`pointer-events: none` icons and labels, a link's inner span) still get the outline. An SVG
  // is one pick, and an empty decorative layer is skipped.
  const deepestAt = (element, x, y) => {
    let node = element;
    for (let depth = 0; depth < 48 && node.localName !== "svg"; depth += 1) {
      const children = node.localName === "slot" ? node.assignedElements()
        : (node.shadowRoot?.children.length ? node.shadowRoot.children : node.children);
      let next = null;
      for (let index = children.length - 1; index >= 0; index -= 1) {
        const child = children[index];
        if (child === overlayHost || !pointInBoxes(child, x, y) || !shownElement(child)) continue;
        if (!child.children.length && getComputedStyle(child).pointerEvents === "none" && paintsNothing(child)) continue;
        next = child;
        break;
      }
      if (!next) return node;
      node = next;
    }
    return node;
  };

  // The element to outline at a viewport point: every element there in paint order, the first that
  // draws something (a transparent layer on top passes the point on), then its deepest child there.
  const elementUnderPoint = (x, y) => {
    const shield = overlay?.shield;
    shield?.style.setProperty("pointer-events", "none", "important");
    overlayHost?.style.setProperty("pointer-events", "none", "important");
    let stack = [];
    try {
      stack = document.elementsFromPoint(x, y);
    } catch (_) {
      const top = document.elementFromPoint(x, y);
      stack = top ? [top] : [];
    } finally {
      shield?.style.setProperty("pointer-events", "auto", "important");
      overlayHost?.style.setProperty("pointer-events", "auto", "important");
    }
    const outside = stack.filter((element) => element !== overlayHost && !overlayHost?.contains(element));
    const candidates = outside.filter((element) => element !== document.documentElement && element !== document.body);
    for (let index = 0; index < candidates.length; index += 1) {
      const candidate = candidates[index];
      const deepest = deepestAt(candidate, x, y);
      if (deepest !== candidate || index === candidates.length - 1 || !paintsNothing(candidate)) return deepest;
    }
    return outside[0] || null;
  };

  // The pick at a point: the hovered element when ↑ walked up to it from the element there.
  const targetAt = (x, y) => {
    const candidate = elementUnderPoint(x, y);
    return hoverTrail.length && candidate && hoveredElement?.contains(candidate) ? hoveredElement : candidate;
  };

  // ↑ outlines the hovered element's parent, ↓ goes back down the same way.
  const walkHover = (up) => {
    if (!hoveredElement?.isConnected || interactionMode !== "select") return false;
    if (up) {
      const parent = hoveredElement.parentElement;
      if (!parent || parent === document.body || parent === document.documentElement) return true;
      hoverTrail.push(hoveredElement);
      hoveredElement = parent;
    } else {
      if (!hoverTrail.length) return true;
      hoveredElement = hoverTrail.pop();
    }
    scheduleOverlayRefresh();
    return true;
  };

  let wheelWalk = 0;
  const onWheel = (event) => {
    if (!enabled || captureHidden || measuring || !event.altKey || !hoveredElement || overChrome(event)) return;
    event.preventDefault();
    event.stopPropagation();
    wheelWalk += event.deltaY;
    while (Math.abs(wheelWalk) >= 40) {
      walkHover(wheelWalk < 0);
      wheelWalk -= Math.sign(wheelWalk) * 40;
    }
  };

  // Pointer protocol: pointerdown arms; drag past the threshold draws a
  // marquee whose pointerup captures a region; a sub-threshold pointerup
  // selects the element. Real pointer sequences suppress the trailing click;
  // a standalone synthetic click still selects (fallback for tests/automation).
  const onPointerDown = (event) => {
    if (!enabled || captureHidden || measuring || pendingAnnotation) return;
    if (overChrome(event)) return;
    event.preventDefault();
    event.stopPropagation();
    event.stopImmediatePropagation();
    if (event.button !== 0) return;
    if (targetMenuOpen()) {
      closeTargetMenu();
      suppressClicksUntil = now() + 500;
      return;
    }
    if (menuTarget) {
      closeMenu();
      suppressClicksUntil = now() + 500;
      scheduleOverlayRefresh();
      return;
    }
    if (interactionMode === "erase") {
      suppressClicksUntil = now() + 500;
      const index = eraseIndexAt(event.clientX, event.clientY);
      if (index >= 0) removeSelectionAt(index);
      hoveredSelectionIndex = eraseIndexAt(event.clientX, event.clientY);
      scheduleOverlayRefresh();
      return;
    }
    const annotationID = interactionMode === "draw" ? String(++annotationSequence) : null;
    pendingPointer = {
      x: event.clientX,
      y: event.clientY,
      shift: event.shiftKey === true,
      annotationID,
      box: interactionMode !== "draw",
    };
    marqueeActive = false;
    if (annotationID) {
      annotationPhase = "drawing";
      try { handler?.postMessage({ type: "annotation_drawing", id: annotationID }); } catch (_) {}
      scheduleOverlayRefresh();
      showAnnotationInkOnly();
    }
  };

  const onPointerUp = (event) => {
    if (!enabled || captureHidden || measuring || pendingAnnotation) return;
    if (overChrome(event) && !pendingPointer) return;
    event.preventDefault();
    event.stopPropagation();
    event.stopImmediatePropagation();
    const armed = pendingPointer;
    const wasMarquee = marqueeActive;
    pendingPointer = null;
    marqueeActive = false;
    if (!armed) return;
    suppressClicksUntil = (globalThis.performance?.now?.() || 0) + 500;
    if (overlay) {
      overlay.marqueeBox.style.display = "none";
    }
    if (wasMarquee) {
      marqueePoints = armed.box
        ? boxPoints(armed, { x: event.clientX, y: event.clientY })
        : [...marqueePoints, { x: event.clientX, y: event.clientY }];
      updateMarqueeBox();
      const bounds = marqueeBounds();
      finalizeRegion(bounds, armed.annotationID, armed.box === true);
      return;
    }
    // Region needs a drag; a tap there is a no-op.
    if (interactionMode === "region") return;
    // Draw mode never element-selects; a tap there is a no-op.
    if (interactionMode === "draw") {
      marqueePoints = [];
      annotationPhase = "idle";
      if (overlay) {
        overlay.strokeSvg.style.display = "none";
        overlay.strokePath.setAttribute("points", "");
      }
      try { handler?.postMessage({ type: "annotation_cancelled", id: armed.annotationID }); } catch (_) {}
      return;
    }
    // Clicks always stack: every click opens a comment bubble for its element
    // (pickElement); an added pick leaves through its bubble or the chat.
    const candidate = targetAt(armed.x, armed.y);
    if (candidate) pickElement(candidate);
  };

  const finalizeRegion = (rect, id, box = false) => {
    // Accept deliberate strokes in any direction, including horizontal or
    // vertical marks whose bounding box has a zero-sized minor axis.
    if (!id || Math.max(rect.width, rect.height) < 8) {
      annotationPhase = "idle";
      marqueePoints = [];
      if (overlay) {
        overlay.strokeSvg.style.display = "none";
        overlay.strokePath.setAttribute("points", "");
      }
      try { handler?.postMessage({ type: "annotation_cancelled", id }); } catch (_) {}
      return;
    }
    // The region moves with every scroller under its center, the window's and an inner pane's.
    const center = boundsForPoints(marqueePoints);
    const scrollers = scrollersAt(center.x + center.width / 2, center.y + center.height / 2);
    const scroll = regionScroll({ scrollers });
    pendingAnnotation = {
      id,
      scrollers,
      pagePoints: marqueePoints.map((point) => ({ x: point.x + scroll.x, y: point.y + scroll.y })),
      colorIndex: colorSequence,
      box,
      elements: box ? elementsInBox(boxOf(marqueePoints)) : [],
    };
    boxElements = [];
    marqueePoints = [];
    annotationPhase = "ink_only";
    hoveredElement = null;
    scheduleOverlayRefresh();
    const request = annotationCaptureDescriptor(id);
    try { handler?.postMessage({ type: "annotation_capture_requested", request }); } catch (_) {}
  };

  const onClickFallback = (event) => {
    if (!enabled || captureHidden || measuring) return;
    if (overChrome(event)) return;
    event.preventDefault();
    event.stopPropagation();
    event.stopImmediatePropagation();
    if (event.button !== 0) return;
    if ((globalThis.performance?.now?.() || 0) < suppressClicksUntil) return;
    if (interactionMode !== "select") return;
    const candidate = targetAt(event.clientX, event.clientY);
    if (candidate) pickElement(candidate);
  };

  const blockPageGesture = (event) => {
    if (!enabled || captureHidden || measuring) return;
    if (overChrome(event)) return;
    event.preventDefault();
    event.stopPropagation();
    event.stopImmediatePropagation();
  };

  const editableTarget = () => {
    const active = document.activeElement;
    return Boolean(active && (active.isContentEditable || ["input", "textarea", "select"].includes(active.localName)));
  };

  // The dock's and the hover's keys: V, R, D, E pick a mode; ↑ and ↓ walk the hover; Return comments
  // on the hovered element; C copies it; P copies its picture (Region: the last area; Shift-P: the page). A page field with focus keeps its typing.
  const onShortcutKey = (event) => {
    if (event.metaKey || event.ctrlKey || editableTarget()) return false;
    const key = event.key.length === 1 ? event.key.toLowerCase() : event.key;
    const modes = { v: "select", r: "region", d: "draw", e: "erase" };
    if (!event.altKey && modes[key]) return setInteractionMode(modes[key]), true;
    if (!event.altKey && key === "m") return requestMeasure(), true;
    if (!event.altKey && key === "p" && event.shiftKey) return pictureOfPage();
    if (!event.altKey && key === "p" && interactionMode === "region") return pictureOfLastRegion();
    if (key === "ArrowUp" || key === "ArrowDown") return walkHover(key === "ArrowUp");
    if (interactionMode !== "select" || !hoveredElement?.isConnected || event.altKey) return false;
    if (key === "Enter") return pickElement(hoveredElement), true;
    if (key === "c") return copyElement(hoveredElement, "copy"), true;
    if (key === "p") return pictureOfElement(hoveredElement);
    return false;
  };

  const onKeyDown = (event) => {
    if (!enabled || captureHidden || measuring) return;
    if (bubbleFocused()) return onBubbleKey(event);
    if (onSendKey(event)) {
      event.preventDefault();
      event.stopPropagation();
      event.stopImmediatePropagation();
      return;
    }
    if (event.key !== "Escape") {
      if (!draft && onShortcutKey(event)) {
        event.preventDefault();
        event.stopPropagation();
        event.stopImmediatePropagation();
      }
      return;
    }
    event.preventDefault();
    event.stopPropagation();
    event.stopImmediatePropagation();
    if (menuTarget) return void closeMenu();
    if (pendingAnnotation || pendingPointer?.annotationID) {
      resetPendingAnnotation(true);
      return;
    }
    // An open bubble without focus (the page took it): Escape closes it as it would inside.
    if (draft) {
      finishDraft(false);
      return;
    }
    // Escape with no bubble open leaves design mode; added picks stay in the chat's composer.
    handler?.postMessage({ type: "exit_requested" });
  };

  const bubbleTextEvents = ["keyup", "keypress", "beforeinput", "input", "compositionstart", "compositionend", "paste", "copy", "cut"];

  const installListeners = () => {
    document.addEventListener("pointermove", onPointerMove, true);
    document.addEventListener("pointerleave", onPointerLeave, true);
    document.addEventListener("pointerdown", onPointerDown, true);
    document.addEventListener("pointerup", onPointerUp, true);
    document.addEventListener("click", onClickFallback, true);
    overlay?.shield.addEventListener("pointermove", onPointerMove, true);
    overlay?.shield.addEventListener("pointerleave", onPointerLeave, true);
    overlay?.shield.addEventListener("pointerdown", onPointerDown, true);
    overlay?.shield.addEventListener("pointerup", onPointerUp, true);
    overlay?.shield.addEventListener("click", onClickFallback, true);
    for (const name of ["mousedown", "mouseup", "dblclick"]) {
      document.addEventListener(name, blockPageGesture, true);
      overlay?.shield.addEventListener(name, blockPageGesture, true);
    }
    document.addEventListener("contextmenu", onContextMenu, true);
    overlay?.shield.addEventListener("contextmenu", onContextMenu, true);
    globalThis.addEventListener("wheel", onWheel, { capture: true, passive: false });
    document.addEventListener("keydown", onKeyDown, true);
    for (const name of bubbleTextEvents) document.addEventListener(name, onBubbleText, true);
    globalThis.addEventListener("scroll", scheduleOverlayRefresh, true);
    globalThis.addEventListener("resize", scheduleOverlayRefresh, true);
    observer = new MutationObserver(onMutations);
    observer.observe(document.documentElement, {
      childList: true,
      subtree: true,
      characterData: true,
      attributes: true,
      attributeFilter: ["id", "class", "style", ...preferredAttributes],
    });
  };

  const removeListeners = () => {
    document.removeEventListener("pointermove", onPointerMove, true);
    document.removeEventListener("pointerleave", onPointerLeave, true);
    document.removeEventListener("pointerdown", onPointerDown, true);
    document.removeEventListener("pointerup", onPointerUp, true);
    document.removeEventListener("click", onClickFallback, true);
    overlay?.shield.removeEventListener("pointermove", onPointerMove, true);
    overlay?.shield.removeEventListener("pointerleave", onPointerLeave, true);
    overlay?.shield.removeEventListener("pointerdown", onPointerDown, true);
    overlay?.shield.removeEventListener("pointerup", onPointerUp, true);
    overlay?.shield.removeEventListener("click", onClickFallback, true);
    for (const name of ["mousedown", "mouseup", "dblclick"]) {
      document.removeEventListener(name, blockPageGesture, true);
      overlay?.shield.removeEventListener(name, blockPageGesture, true);
    }
    document.removeEventListener("contextmenu", onContextMenu, true);
    overlay?.shield.removeEventListener("contextmenu", onContextMenu, true);
    globalThis.removeEventListener("wheel", onWheel, { capture: true });
    pendingPointer = null;
    marqueeActive = false;
    marqueePoints = [];
    document.removeEventListener("keydown", onKeyDown, true);
    for (const name of bubbleTextEvents) document.removeEventListener(name, onBubbleText, true);
    globalThis.removeEventListener("scroll", scheduleOverlayRefresh, true);
    globalThis.removeEventListener("resize", scheduleOverlayRefresh, true);
    observer?.disconnect();
    observer = null;
    if (overlayFrame) cancelAnimationFrame(overlayFrame);
    overlayFrame = 0;
    cancelSelectionRecovery();
    cancelMutationEmission();
  };

  const api = {
    enable() {
      if (!enabled) {
        enabled = true;
        revision += 1;
        createOverlay();
        installListeners();
        scheduleOverlayRefresh();
      }
      return emit();
    },

    destroy() {
      if (enabled || selectedReferences.length || regionReferences.length || edits.size || overlayHost) revision += 1;
      enabled = false;
      sendTarget = null;
      removeListeners();
      restoreAll();
      selectedReferences.length = 0;
      regionReferences.length = 0;
      pendingAnnotation = null;
      annotationPhase = "idle";
      draft = null;
      setActiveReference(null);
      selectionIdentityNeedsRefresh = false;
      selectionRecoveryAttemptsRemaining = 0;
      cancelSelectionRecovery();
      hoveredElement = null;
      hoveredSelectionIndex = null;
      overlayHost?.remove();
      overlayHost = null;
      overlay = null;
      captureHidden = false;
      captureSelectionValid = true;
      lastMutationEmissionAt = 0;
      lastMutationEmissionSignature = "";
      const finalSnapshot = snapshot();
      try { delete globalThis.__cmuxDesignMode; } catch (_) { globalThis.__cmuxDesignMode = undefined; }
      return finalSnapshot;
    },

    snapshot,

    clearSelection() {
      return clearSelection();
    },

    // The bubble's, thread cards', dock's and menu's words in the app's language: `{placeholder, add,
    // save, send, sending, sent, answered, failed, resolve, addButton, delete, cancel, saveButton, select,
    // region, draw, erase, measure, done, comment, copy, copyHTML, copySelector, selectParent, copied, picture}`.
    configure(words) {
      for (const key of ["placeholder", "add", "save", "send", "sending", "sent", "answered", "failed", "resolve",
        "addButton", "delete", "cancel", "saveButton", "select", "region", "draw", "erase", "measure", "done", "comment", "copy",
        "copyHTML", "copySelector", "selectParent", "copied", "picture", "sendButton", "sendTo", "move"]) {
        if (typeof words?.[key] === "string" && words[key]) strings[key] = bounded(words[key], 120);
      }
      // The count's words per plural sample (`{"1": "{n} annotation", "2": "{n} annotations"}`).
      const forms = words?.countForms;
      if (forms && typeof forms === "object") {
        const kept = Object.entries(forms)
          .filter(([key, value]) => /^[0-9]+$/.test(key) && typeof value === "string" && value.includes("{n}"))
          .slice(0, 12)
          .map(([key, value]) => [key, bounded(value, 120)]);
        if (kept.length) countForms = Object.fromEntries(kept);
      }
      if (typeof words?.countLocale === "string" && /^[A-Za-z0-9_-]+$/.test(words.countLocale)) {
        countLocale = words.countLocale.replaceAll("_", "-").slice(0, 32);
      }
      refreshDock();
      return snapshot();
    },

    // The agent chat's number for each pick, `{selector: number}` (the chat's annotations chip).
    setPinNumbers(numbers) {
      pinNumbers = new Map(
        Object.entries(numbers && typeof numbers === "object" ? numbers : {})
          .filter(([key, value]) => typeof key === "string" && Number.isInteger(value) && value > 0 && value < 10000)
          .slice(0, 500),
      );
      refreshPins();
      return true;
    },

    // The open bubble's text, as typed (automation and captures; a person types into the field).
    draft(text) {
      if (!draft || !overlay) return snapshot();
      overlay.field.value = bounded(String(text ?? ""), maxCommentCharacters);
      fitField();
      positionBubble();
      return snapshot();
    },

    // Return in the open bubble: adds the pick with its comment.
    commit() {
      return finishDraft(true);
    },

    setComposerFrame(x, y, width, height) {
      if ([x, y, width, height].every((value) => Number.isFinite(value)) && width > 0 && height > 0) {
        composerFrame = { x, y, width, height };
        if (hoveredElement) {
          hoveredElement = null;
          scheduleOverlayRefresh();
        }
      } else {
        composerFrame = null;
      }
      return snapshot();
    },

    clearHover() {
      if (hoveredElement) {
        hoveredElement = null;
        scheduleOverlayRefresh();
      }
      return snapshot();
    },

    flashSelection(index) {
      const position = Number(index);
      if (!Number.isInteger(position) || position < 0) return snapshot();
      createOverlay();
      if (position < selectedReferences.length) {
        const element = referenceElement(selectedReferences[position], false);
        try { element?.scrollIntoView({ block: "nearest" }); } catch (_) {}
        refreshOverlay();
        const outline = overlay?.selectionOutlines[position];
        try {
          outline?.animate?.(
            [
              { boxShadow: "0 0 0 6px rgba(10, 132, 255, 0.55)" },
              { boxShadow: "0 0 0 0 rgba(10, 132, 255, 0)" },
            ],
            { duration: 650 }
          );
        } catch (_) {}
      } else if (position < selectedReferences.length + regionReferences.length) {
        refreshOverlay();
        const outline = overlay?.regionOutlines[position - selectedReferences.length];
        try {
          outline?.animate?.(
            [
              { boxShadow: "0 0 0 6px rgba(10, 132, 255, 0.55)" },
              { boxShadow: "0 0 0 0 rgba(10, 132, 255, 0)" },
            ],
            { duration: 650 }
          );
        } catch (_) {}
      }
      return snapshot();
    },

    setSelectionHover(selection) {
      const position = selection == null ? null : selectionIndex(selection);
      const selectionCount = selectedReferences.length + regionReferences.length;
      hoveredSelectionIndex = Number.isInteger(position) && position >= 0 && position < selectionCount
        ? position
        : null;
      hoveredElement = null;
      refreshOverlay();
      return snapshot();
    },

    // Measure over the page (true) or not: while it is, design mode's outlines, pins, dock and keys
    // stand aside, and an open bubble keeps what it has.
    setMeasuring(on) {
      measuring = on === true;
      if (measuring) {
        resetPendingAnnotation(true);
        closeMenu();
        if (draft) finishDraft(!draft.isNew || overlay.field.value.trim().length > 0);
        hoveredElement = null;
        hideOverlay();
      } else {
        refreshOverlay();
      }
      return snapshot();
    },

    // The dock's mode: `select`, `region`, `draw` or `erase` (anything else is `select`).
    setMode(value) {
      setInteractionMode(value);
      return snapshot();
    },

    select(selector, stack) {
      let element = null;
      try { element = document.querySelector(String(selector || "")); } catch (_) {}
      return element ? selectElement(element, stack === true) : snapshot();
    },

    composerState,

    removeSelection(selection) {
      return removeSelectionAt(selectionIndex(selection));
    },

    // Where Send can go: `{targets: [{id, name, kind}], default}`, kind `chat`, `terminal` or
    // `chief`. A picked target the list no longer has falls back to the default.
    setSendTargets(value) {
      // An open menu keeps its rows: the list waits for it to close.
      if (targetMenuOpen() && sendTargets.length) {
        pendingTargets = value;
        return sendTargets.length;
      }
      return applySendTargets(value);
    },

    // The app delivered (`ok`) the picks a `send_all` asked for: the ones at `selectors` leave the
    // page; a pick added while the send ran stays for the next Send.
    sendFinished(ok, selectors) {
      if (ok !== true) return snapshot();
      if (!Array.isArray(selectors)) return clearSelection();
      for (const selector of selectors) {
        if (typeof selector === "string") removeSelectionAt(selectionIndex(selector));
      }
      return snapshot();
    },

    // Whether Command-Return sends a pick to the agent as a comment thread (the app's chat keeps them).
    setSendAvailable(available) {
      sendAvailable = available === true;
      if (draft && overlay) {
        overlay.bubbleHint.textContent = (draft.isNew ? strings.add : strings.save) + (sendAvailable ? ` · ${strings.send}` : "");
      }
      return sendAvailable;
    },

    // The thread of the pick at `selection` (its selector): `{state, reply}` with state `sending`,
    // `sent`, `answered` or `failed`, shown in a card beside its pin; null takes the card away.
    // False when no pick has that selector.
    setThread(selection, value) {
      const index = selectionIndex(selection);
      const reference = Number.isInteger(index) && index >= 0 ? selectedReferences[index] : null;
      if (!reference) return false;
      const states = ["sending", "sent", "answered", "failed"];
      reference.thread = value && states.includes(value.state)
        ? { state: value.state, reply: bounded(String(value.reply ?? ""), maxReplyCharacters) }
        : null;
      refreshOverlay();
      return true;
    },

    // A kept comment thread put back on its element (the selector it was picked at): an added pick
    // with `comment` and the thread card `value`, as when it was sent. False when no element has
    // that selector any more (the page changed), so the app knows the thread has no place here.
    restoreThread(selector, comment, value) {
      selector = String(selector || "");
      let element = null;
      try { element = document.querySelector(selector); } catch (_) {}
      if (!element || element === overlayHost || overlayHost?.contains(element)) return false;
      let reference = selectedReferences.find((candidate) => candidate.baseline?.selector === selector);
      if (!reference) {
        const baseline = baselineFor(element);
        // Another selector now names the element: its card would not be the thread's.
        if (!baseline || baseline.selector !== selector) return false;
        reference = { element, baseline, identity: identityFor(element), colorIndex: colorSequence++ };
        selectedReferences.push(reference);
      }
      reference.comment = bounded(String(comment ?? "").trim(), maxCommentCharacters);
      reference.added = true;
      api.setThread(selector, value);
      revision += 1;
      emit();
      return true;
    },

    // Measure's Copy for Agent (BrowserMeasureScript, the same world): `element` becomes an added pick whose
    // comment is `text`, the box's numbers, so it reaches the chat as any pick does, with its crop and pin.
    addMeasured(element, text) {
      if (!(element instanceof Element) || element === overlayHost || overlayHost?.contains(element)) return false;
      const baseline = baselineFor(element);
      if (!baseline) return false;
      let reference = selectedReferences.find((candidate) => candidate.element === element);
      if (!reference) {
        reference = { element, baseline, identity: identityFor(element), colorIndex: colorSequence++ };
        selectedReferences.push(reference);
      }
      reference.comment = bounded(String(text ?? "").trim(), maxCommentCharacters);
      reference.added = true;
      revision += 1;
      emit();
      return true;
    },

    applyStyle(property, value) {
      property = String(property || "").trim().toLowerCase();
      value = bounded(String(value ?? "").trim(), maxStyleValueCharacters);
      const element = resolveSelectedElement();
      if (!element || !styleProperties.has(property)) return snapshot();
      if (!value) return api.revert(`style:${property}`);
      value = canonicalStyleValue(property, value);
      if (!value) return snapshot();
      const id = `style:${property}`;
      const previous = edits.get(id);
      const original = previous?.original_value
        ?? selectedBaseline?.computed_styles?.[property]
        ?? getComputedStyle(element).getPropertyValue(property).trim();
      edits.set(id, { id, kind: "style", property, original_value: original, value });
      applyEditsTo(element);
      revision += 1;
      scheduleOverlayRefresh();
      return emit();
    },

    applyText(value) {
      const element = resolveSelectedElement();
      if (!element || !selectedBaseline?.text_editable) return snapshot();
      const id = "text:text-content";
      edits.set(id, {
        id, kind: "text", property: "text-content",
        original_value: selectedBaseline.text_content,
        value: bounded(String(value ?? ""), maxTextCharacters),
      });
      applyEditsTo(element);
      revision += 1;
      scheduleOverlayRefresh();
      return emit();
    },

    revert(id) {
      const edit = edits.get(String(id || ""));
      if (!edit) return snapshot();
      edits.delete(edit.id);
      if (edit.kind === "style") restoreStyleProperty(edit.property);
      else restoreText();
      const element = resolveSelectedElement();
      if (element) applyEditsTo(element);
      revision += 1;
      scheduleOverlayRefresh();
      return emit();
    },

    revertAll() {
      if (!edits.size) return snapshot();
      restoreAll();
      revision += 1;
      scheduleOverlayRefresh();
      return emit();
    },

    prepareAnnotationCapture(id) {
      const descriptor = annotationCaptureDescriptor(id);
      if (!descriptor) return null;
      annotationPhase = "capturing";
      showAnnotationInkOnly();
      // Synchronize page layout before WebKit snapshots the ink-only frame.
      document.documentElement.getBoundingClientRect();
      return annotationCaptureDescriptor(id);
    },

    annotationCaptureDescriptor(id) {
      return annotationCaptureDescriptor(id);
    },

    completeAnnotationCapture(
      id,
      x,
      y,
      width,
      height,
      expectedScrollX,
      expectedScrollY,
      expectedViewportWidth,
      expectedViewportHeight,
    ) {
      const descriptor = annotationCaptureDescriptor(id);
      const values = [x, y, width, height, expectedScrollX, expectedScrollY,
        expectedViewportWidth, expectedViewportHeight];
      if (!descriptor || !values.every(Number.isFinite)
          || width <= 0 || height <= 0
          || descriptor.scroll_x !== expectedScrollX
          || descriptor.scroll_y !== expectedScrollY
          || descriptor.viewport.width !== expectedViewportWidth
          || descriptor.viewport.height !== expectedViewportHeight) {
        return null;
      }
      // `x`, `y` are viewport points; the window's scroll matched, inner scrollers add theirs.
      const scroll = regionScroll(pendingAnnotation);
      regionReferences.push({
        id: pendingAnnotation.id,
        scrollers: pendingAnnotation.scrollers || [],
        pageX: x + scroll.x,
        pageY: y + scroll.y,
        width,
        height,
        pagePoints: pendingAnnotation.pagePoints.map((point) => ({ ...point })),
        colorIndex: pendingAnnotation.colorIndex,
        box: pendingAnnotation.box === true,
        elements: [...(pendingAnnotation.elements || [])],
        added: false,
        comment: "",
      });
      // Keep the prompt and overlay bounded during a long drawing session.
      if (regionReferences.length > maxAnnotationReferences) {
        regionReferences.splice(0, regionReferences.length - maxAnnotationReferences);
        hoveredSelectionIndex = null;
      }
      colorSequence += 1;
      pendingAnnotation = null;
      annotationPhase = "captured";
      if (overlay) {
        overlay.strokeSvg.style.display = "none";
        overlay.strokePath.setAttribute("points", "");
      }
      revision += 1;
      // Native capture completion is the authoritative phase transition.
      // Reconcile it directly so a frame request paused during WebKit's
      // snapshot cannot strand the outline behind an outstanding frame token.
      refreshOverlay();
      // The region waits for its comment, as a pick does: Return adds it to the chat.
      if (draft) finishDraft(!draft.isNew || overlay.field.value.trim().length > 0);
      openDraft(regionReferences[regionReferences.length - 1], true);
      return emit();
    },

    cancelAnnotationCapture(id) {
      if (pendingAnnotation?.id !== String(id || "")) return snapshot();
      resetPendingAnnotation(false);
      return snapshot();
    },

    // cmux put the picture `requestPicture` asked for on the clipboard (`copied`), or could not.
    pictureCopied(copied) {
      if (copied) flashCopied(pictureElement);
      pictureElement = null;
      return true;
    },

    prepareCapture() {
      captureHidden = true;
      hideOverlay();
      // Force style/layout synchronization before WebKit's snapshot callback;
      // requestAnimationFrame can stop entirely for a hidden or navigating document.
      document.documentElement.getBoundingClientRect();
      return snapshot();
    },

    finishCapture() {
      captureHidden = false;
      captureSelectionValid = true;
      // Restore synchronously. Native keeps a visual shield above the webview
      // until an after-screen-updates snapshot confirms this state has painted.
      refreshOverlay();
      document.documentElement.getBoundingClientRect();
      return snapshot();
    },
  };

  globalThis.__cmuxDesignMode = api;
})();
