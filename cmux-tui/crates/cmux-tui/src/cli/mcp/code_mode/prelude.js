
(() => {
  const native = globalThis.__cmuxNative;
  delete globalThis.__cmuxNative;
  const format = (value) => {
    if (typeof value === "string") return value;
    try { const text = JSON.stringify(value); return text === undefined ? String(value) : text; }
    catch { return String(value); }
  };
  const encode = (value) => {
    try { const text = JSON.stringify(value); return text === undefined ? "null" : text; }
    catch { return JSON.stringify(String(value)); }
  };
  const log = (level) => (...args) => native.log(level, args.map(format).join(" "));
  globalThis.console = { log: log("log"), info: log("info"), warn: log("warn"), error: log("error"), debug: log("debug") };
  // A change answers {value: {...new ids}, revision, generation}; models read the new ids
  // from the top too (`r.terminal_id`), so they are there as well as under `value`
  // (tests/tool-evals: 6 of 9 models read the top level).
  const flat = (result) => {
    if (!result || typeof result !== "object" || Array.isArray(result)) return result;
    const inner = result.value;
    if (!inner || typeof inner !== "object" || Array.isArray(inner) || !("revision" in result)) return result;
    return { ...inner, ...result };
  };
  const call = (name, args) => {
    const answer = JSON.parse(native.call(String(name), JSON.stringify(args ?? {})));
    if (answer.ok) return flat(answer.value);
    const error = new Error(`${name}: ${answer.message}`);
    error.cmux = answer.error;
    throw error;
  };
  const base = { call, docs: (query) => JSON.parse(native.docs(String(query ?? ""))) };
  const noTimers = () => {
    throw new Error("a cmux script has no timers; wait for terminal text with cmux.terminal_wait({terminal, pattern, timeout_ms})");
  };
  globalThis.setTimeout = noTimers;
  globalThis.setInterval = noTimers;
  globalThis.cmux = new Proxy(base, {
    get(target, key) {
      if (key in target) return target[key];
      if (typeof key !== "string" || key === "then") return undefined;
      // A Promise, so `.catch()` and `.then()` work as on any async API (the call itself
      // runs now, in order). tests/tool-evals: `cmux.terminal_wait(...).catch(() => {})`
      // threw "not a function" for 22 calls across models.
      return (args) => new Promise((resolve, reject) => {
        try { resolve(call(key, args)); } catch (error) { reject(error); }
      });
    },
  });
  // `cu.click({...})` is `cmux.cu_click({...})`: cmux Computer Use as a namespace, so a
  // script reads like the steps it takes. camelCase works too (`cu.listWindows`).
  // `cu.elements(tree)` flattens a get_ui_tree result (or element) depth first, and
  // `cu.find(tree, {role, name, value})` answers the first match (a string is equal, a
  // RegExp tests; a function is a predicate), `cu.findAll` every one; no calls.
  const elements = (tree) => {
    const out = [];
    const stack = [tree && tree.root ? tree.root : tree];
    while (stack.length) {
      const element = stack.pop();
      if (!element || typeof element !== "object") continue;
      out.push(element);
      const children = Array.isArray(element.children) ? element.children : [];
      for (let i = children.length - 1; i >= 0; i--) stack.push(children[i]);
    }
    return out;
  };
  const matches = (match) => typeof match === "function" ? match : (element) =>
    Object.entries(match ?? {}).every(([key, want]) => want instanceof RegExp
      ? want.test(String(element[key] ?? "")) : element[key] === want);
  const helpers = {
    elements,
    find: (tree, match) => elements(tree).find(matches(match)),
    findAll: (tree, match) => elements(tree).filter(matches(match)),
  };
  globalThis.cu = new Proxy(helpers, {
    get(target, key) {
      if (key in target) return target[key];
      if (typeof key !== "string" || key === "then") return undefined;
      const tool = "cu_" + key.replace(/[A-Z]/g, (c) => "_" + c.toLowerCase());
      return (args) => globalThis.cmux[tool](args);
    },
  });
  // `ip.tap({...})` is `cmux.ip_tap({...})`: cmux iPhone Use, the same way. `ip.find(tree,
  // {role, label})` finds an element of an ip.get_ui_tree result (`tree.tree`, or the tree);
  // `ip.center(element)` is its frame's center in points, for x and y.
  const ipTree = (tree) => tree && tree.tree && typeof tree.tree === "object" ? tree.tree : tree;
  const ipHelpers = {
    elements: (tree) => elements(ipTree(tree)),
    find: (tree, match) => elements(ipTree(tree)).find(matches(match)),
    findAll: (tree, match) => elements(ipTree(tree)).filter(matches(match)),
    center: (element) => element && element.frame
      ? { x: element.frame.x + element.frame.width / 2, y: element.frame.y + element.frame.height / 2 }
      : undefined,
  };
  globalThis.ip = new Proxy(ipHelpers, {
    get(target, key) {
      if (key in target) return target[key];
      if (typeof key !== "string" || key === "then") return undefined;
      const tool = "ip_" + key.replace(/[A-Z]/g, (c) => "_" + c.toLowerCase());
      return (args) => globalThis.cmux[tool](args);
    },
  });
  // The usual cause: an array method on a list's answer, which is {items: [...]} (8 of 1,100
  // sampled cmux_exec calls, 2026-11-09 audit). QuickJS's message names no method.
  const notAFunction = (message) => /not a function/.test(message)
    ? `${message} (an answer is an object, not an array: cmux's lists are {items: [...]}, so use .items.map(...); another server's tool names its own fields)`
    : message;
  // `({cmux}) => {...}` takes the object a function script is called with: cmux itself.
  base.cmux = globalThis.cmux;
  base.cu = globalThis.cu;
  base.ip = globalThis.ip;
  globalThis.__cmuxFinish = (promise) => promise.then(
    (value) => native.done(true, encode(value)),
    (error) => native.done(false, encode({
      code: "script.error",
      message: notAFunction(String(error && error.message !== undefined ? error.message : error)),
      stack: error && error.stack ? String(error.stack) : undefined,
      cmux: error && error.cmux,
    })),
  );
})();
