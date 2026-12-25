// Built by cmux app pack from src/main.ts. Do not edit.
(() => {
  var __defProp = Object.defineProperty;
  var __returnValue = (v) => v;
  function __exportSetter(name, newValue) {
    this[name] = __returnValue.bind(null, newValue);
  }
  var __export = (target, all) => {
    for (var name in all)
      __defProp(target, name, {
        get: all[name],
        enumerable: true,
        configurable: true,
        set: __exportSetter.bind(all, name)
      });
  };
  var exports_main = {};
  __export(exports_main, {
    renderCard: () => renderCard,
    renderSection: () => renderSection
  });
  var g = globalThis;
  var cmux = g.cmux;
  var { signal, computed, effect, onCleanup, untrack } = g;
  var {
    VStack,
    HStack,
    ZStack,
    LazyVStack,
    Group,
    ForEach,
    Reorderable,
    Text,
    Icon,
    Image,
    Button,
    Menu,
    Spacer,
    Divider,
    Row,
    Badge,
    EmptyState,
    Panel,
    Toggle,
    Slider,
    TextField,
    ProgressView,
    Circle,
    Capsule,
    Rectangle,
    RoundedRectangle,
    Line,
    Particles
  } = g;
  function section(render) {
    return render;
  }
  function chatWidget(render) {
    return render;
  }
  var todo_default = {
    root: "main",
    elements: {
      main: {
        type: "Panel",
        props: {
          title: "Todos"
        },
        children: [
          "summary",
          "add-row",
          "div",
          "list",
          "empty"
        ]
      },
      summary: {
        type: "Stack",
        props: {
          direction: "horizontal",
          spacing: 6
        },
        children: [
          "count-text",
          "sp",
          "count-badge"
        ]
      },
      "count-text": {
        type: "Text",
        props: {
          text: "Tasks",
          font: "caption",
          color: "secondary"
        },
        children: []
      },
      sp: {
        type: "Spacer",
        props: {},
        children: []
      },
      "count-badge": {
        type: "Badge",
        props: {
          text: {
            $template: "${/todos/length}"
          },
          tone: "accent"
        },
        children: []
      },
      "add-row": {
        type: "Stack",
        props: {
          direction: "horizontal",
          spacing: 6
        },
        children: [
          "new-field",
          "add-btn"
        ]
      },
      "new-field": {
        type: "TextField",
        props: {
          value: {
            $bindState: "/newTodo"
          },
          placeholder: "Add a task"
        },
        on: {
          submit: {
            action: "pushState",
            params: {
              statePath: "/todos",
              value: {
                id: "$id",
                title: {
                  $state: "/newTodo"
                },
                done: false
              },
              clearStatePath: "/newTodo"
            }
          }
        },
        children: []
      },
      "add-btn": {
        type: "Button",
        props: {
          label: "Add"
        },
        on: {
          press: {
            action: "pushState",
            params: {
              statePath: "/todos",
              value: {
                id: "$id",
                title: {
                  $state: "/newTodo"
                },
                done: false
              },
              clearStatePath: "/newTodo"
            }
          }
        },
        children: []
      },
      div: {
        type: "Divider",
        props: {},
        children: []
      },
      list: {
        type: "Stack",
        props: {
          spacing: 4
        },
        repeat: {
          statePath: "/todos",
          key: "id"
        },
        children: [
          "item"
        ]
      },
      item: {
        type: "Stack",
        props: {
          direction: "horizontal",
          spacing: 6
        },
        children: [
          "item-toggle",
          "item-sp",
          "item-del"
        ]
      },
      "item-toggle": {
        type: "Toggle",
        props: {
          checked: {
            $bindItem: "done"
          },
          label: {
            $item: "title"
          }
        },
        children: []
      },
      "item-sp": {
        type: "Spacer",
        props: {},
        children: []
      },
      "item-del": {
        type: "Button",
        props: {
          label: "✕"
        },
        on: {
          press: {
            action: "removeState",
            params: {
              statePath: "/todos",
              index: {
                $index: true
              }
            }
          }
        },
        children: []
      },
      empty: {
        type: "Text",
        props: {
          text: "All clear. Add a task above.",
          font: "caption",
          color: "secondary"
        },
        visible: {
          $state: "/todos/length",
          eq: 0
        },
        children: []
      }
    },
    state: {
      newTodo: "",
      todos: [
        {
          id: "1",
          title: "Review open PRs",
          done: false
        },
        {
          id: "2",
          title: "Write release notes",
          done: false
        },
        {
          id: "3",
          title: "Reply to Aziz",
          done: true
        },
        {
          id: "4",
          title: "Fix sidebar spacing",
          done: false
        }
      ]
    }
  };
  var catalog_default = {
    "//": "The parts an agent may use, in json-render's catalog terms. The extension draws only these, each as a cmux kit view; generate/generate.ts turns the same file into json-render's prompt.",
    components: {
      Panel: { description: "A titled group on the app's card surface. Use one per widget.", children: true, props: { title: { type: "string" } } },
      Stack: { description: "Lays children out vertically (default) or horizontally.", children: true, props: { direction: { enum: ["vertical", "horizontal"] }, spacing: { type: "number" } } },
      Text: { description: "A label.", props: { text: { type: "string", required: true }, font: { enum: ["title3", "headline", "body", "callout", "caption"] }, color: { enum: ["primary", "secondary", "accent", "success", "warning", "danger"] } } },
      Row: { description: "A list row with a title, optional subtitle and SF Symbol.", props: { title: { type: "string", required: true }, subtitle: { type: "string" }, symbol: { type: "string" }, tint: { enum: ["primary", "secondary", "accent", "success", "warning", "danger"] } } },
      Button: { description: "A button. on.press runs an action.", events: ["press"], props: { label: { type: "string", required: true } } },
      TextField: { description: "A one-line text input. Bind value with $bindState. on.submit runs on Return.", events: ["submit"], props: { value: { type: "string" }, placeholder: { type: "string" } } },
      Toggle: { description: "A switch with a label. Bind checked with $bindState or $bindItem.", props: { checked: { type: "boolean" }, label: { type: "string" } } },
      Badge: { description: "A small count or status pill.", props: { text: { type: "string", required: true }, tone: { enum: ["secondary", "accent", "success", "warning", "danger"] } } },
      ProgressView: { description: "A progress bar, value 0 to 1.", props: { value: { type: "number" } } },
      EmptyState: { description: "A centered empty or error message.", props: { title: { type: "string", required: true }, message: { type: "string" }, symbol: { type: "string" } } },
      Divider: { description: "A thin separator line.", props: {} },
      Spacer: { description: "Flexible space inside a horizontal Stack.", props: {} }
    },
    actions: ["setState", "pushState", "removeState"],
    limits: { elements: 200, depth: 24 }
  };
  var CATALOG = catalog_default;
  var isObj = (v) => typeof v === "object" && v !== null && !Array.isArray(v);
  function check(spec) {
    if (!isObj(spec) || typeof spec.root !== "string" || !isObj(spec.elements))
      return ["a spec is {root, elements, state?}"];
    const elements = spec.elements;
    const keys = Object.keys(elements);
    const issues = [];
    if (keys.length > CATALOG.limits.elements)
      issues.push(`${keys.length} elements, more than ${CATALOG.limits.elements}`);
    if (!(spec.root in elements))
      issues.push(`root "${spec.root}" is not an element`);
    for (const key of keys) {
      const el = elements[key];
      if (!isObj(el)) {
        issues.push(`${key}: not an object`);
        continue;
      }
      const part = CATALOG.components[String(el.type)];
      if (!part) {
        issues.push(`${key}: "${String(el.type)}" is not in the catalog`);
        continue;
      }
      const props = isObj(el.props) ? el.props : {};
      for (const name of Object.keys(props))
        if (!(name in part.props))
          issues.push(`${key}: ${el.type} has no prop "${name}"`);
      for (const [name, p] of Object.entries(part.props)) {
        const v = props[name];
        if (p.required && v == null)
          issues.push(`${key}: ${el.type} needs "${name}"`);
        if (p.enum && typeof v === "string" && !p.enum.includes(v))
          issues.push(`${key}: ${name} "${v}" is not one of ${p.enum.join(", ")}`);
      }
      const children = el.children ?? [];
      if (!Array.isArray(children))
        issues.push(`${key}: children is not a list`);
      else {
        if (children.length && !part.children && !el.repeat)
          issues.push(`${key}: ${el.type} takes no children`);
        for (const c of children)
          if (!(String(c) in elements))
            issues.push(`${key}: child "${String(c)}" is not an element`);
      }
      if (el.repeat !== undefined && !(isObj(el.repeat) && typeof el.repeat.statePath === "string"))
        issues.push(`${key}: repeat needs a statePath`);
      if (el.on !== undefined) {
        if (!isObj(el.on))
          issues.push(`${key}: on is not an object`);
        else
          for (const [event, b] of Object.entries(el.on)) {
            if (!(part.events ?? []).includes(event))
              issues.push(`${key}: ${el.type} has no event "${event}"`);
            if (!isObj(b) || !CATALOG.actions.includes(String(b.action)))
              issues.push(`${key}: action "${isObj(b) ? String(b.action) : "?"}" is not in the catalog`);
          }
      }
    }
    const walk = (key, path) => {
      if (path.includes(key)) {
        issues.push(`${key}: a cycle through ${path.join(" > ")}`);
        return;
      }
      if (path.length >= CATALOG.limits.depth) {
        issues.push(`${key}: deeper than ${CATALOG.limits.depth}`);
        return;
      }
      const el = elements[key];
      if (isObj(el) && Array.isArray(el.children)) {
        for (const c of el.children)
          if (String(c) in elements)
            walk(String(c), [...path, key]);
      }
    };
    if (!issues.length)
      walk(spec.root, []);
    return issues;
  }
  var parts = (pointer) => pointer.split("/").slice(1).map((p) => p.replace(/~1/g, "/").replace(/~0/g, "~"));
  function getAt(root, pointer) {
    let at = root;
    for (const p of parts(pointer))
      at = isObj(at) || Array.isArray(at) ? at[p] : undefined;
    return at;
  }
  function setAt(root, pointer, value) {
    const [head, ...rest] = parts(pointer);
    if (head === undefined)
      return value;
    const tail = rest.length ? "/" + rest.join("/") : "";
    if (Array.isArray(root)) {
      const copy = root.slice();
      copy[Number(head)] = tail ? setAt(copy[Number(head)], tail, value) : value;
      return copy;
    }
    const obj = isObj(root) ? root : {};
    return { ...obj, [head]: tail ? setAt(obj[head], tail, value) : value };
  }
  function createState(initial, save) {
    const [state, setState] = signal(initial);
    return {
      state,
      get: (pointer) => getAt(state(), pointer),
      set: (pointer, value) => {
        const next = setAt(state(), pointer, value);
        setState(next);
        save?.(next);
      }
    };
  }
  var itemPath = (scope, field) => scope.at ? `${scope.at().path}/${field}` : `/__none/${field}`;
  var nextId = 0;
  var newId = () => `${Date.now().toString(36)}-${(nextId++).toString(36)}`;
  function evaluate(cond, s, scope) {
    if (cond === undefined)
      return true;
    if (typeof cond === "boolean")
      return cond;
    if (Array.isArray(cond))
      return cond.every((c) => evaluate(c, s, scope));
    if (!isObj(cond))
      return false;
    if (Array.isArray(cond.$and))
      return cond.$and.every((c) => evaluate(c, s, scope));
    if (Array.isArray(cond.$or))
      return cond.$or.some((c) => evaluate(c, s, scope));
    const left = "$state" in cond ? s.get(String(cond.$state)) : ("$item" in cond) ? s.get(itemPath(scope, String(cond.$item))) : ("$index" in cond) ? scope.at?.().index : undefined;
    const right = (v) => isObj(v) && ("$state" in v) ? s.get(String(v.$state)) : v;
    let out = !!left;
    if ("eq" in cond)
      out = left === right(cond.eq);
    else if ("neq" in cond)
      out = left !== right(cond.neq);
    else if ("gt" in cond)
      out = Number(left) > Number(right(cond.gt));
    else if ("gte" in cond)
      out = Number(left) >= Number(right(cond.gte));
    else if ("lt" in cond)
      out = Number(left) < Number(right(cond.lt));
    else if ("lte" in cond)
      out = Number(left) <= Number(right(cond.lte));
    return cond.not === true ? !out : out;
  }
  function resolve(v, s, scope) {
    if (Array.isArray(v))
      return v.map((x) => resolve(x, s, scope));
    if (!isObj(v))
      return v === "$id" ? newId() : v;
    if ("$state" in v)
      return s.get(String(v.$state));
    if ("$bindState" in v)
      return s.get(String(v.$bindState));
    if ("$item" in v)
      return s.get(itemPath(scope, String(v.$item)));
    if ("$bindItem" in v)
      return s.get(itemPath(scope, String(v.$bindItem)));
    if ("$index" in v)
      return scope.at?.().index;
    if ("$cond" in v)
      return resolve(evaluate(v.$cond, s, scope) ? v.$then : v.$else, s, scope);
    if ("$template" in v)
      return String(v.$template).replace(/\$\{([^}]+)\}/g, (_, p) => String(s.get(p) ?? ""));
    return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, resolve(x, s, scope)]));
  }
  function bound(v, scope) {
    if (!isObj(v))
      return null;
    if ("$bindState" in v)
      return String(v.$bindState);
    if ("$bindItem" in v && scope.at)
      return itemPath(scope, String(v.$bindItem));
    return null;
  }
  function run(binding, s, scope) {
    if (!binding)
      return;
    const p = resolve(binding.params ?? {}, s, scope) ?? {};
    const path = String(p.statePath ?? "");
    if (binding.action === "setState")
      s.set(path, p.value);
    else if (binding.action === "pushState") {
      const list = s.get(path);
      s.set(path, [...Array.isArray(list) ? list : [], p.value]);
      if (typeof p.clearStatePath === "string")
        s.set(p.clearStatePath, "");
    } else if (binding.action === "removeState") {
      const list = s.get(path);
      if (Array.isArray(list))
        s.set(path, list.filter((_, i) => i !== Number(p.index)));
    }
  }
  function draw(spec, key, s, scope = {}) {
    const el = spec.elements[key];
    const props = el.props ?? {};
    const live = (name) => () => resolve(props[name], s, scope);
    const str = (name) => () => String(live(name)() ?? "");
    const kids = (sc) => (el.children ?? []).map((c) => draw(spec, c, s, sc));
    let children;
    if (el.repeat) {
      const path = el.repeat.statePath;
      const keyField = el.repeat.key;
      const items = computed(() => {
        const v = s.get(path);
        return Array.isArray(v) ? v : [];
      });
      children = [ForEach({ items, key: (item, i) => String(keyField && isObj(item) ? item[keyField] : i) }, (_item, itemKey) => {
        const at = () => {
          const index = items().findIndex((it, i) => String(keyField && isObj(it) ? it[keyField] : i) === itemKey);
          return { path: `${path}/${index}`, index };
        };
        return VStack({ spacing: 2 }, kids({ at }));
      })];
    } else
      children = kids(scope);
    let view;
    switch (el.type) {
      case "Panel":
        view = Panel({ title: props.title == null ? undefined : str("title") }, children);
        break;
      case "Stack":
        view = (props.direction === "horizontal" ? HStack : VStack)({ spacing: Number(props.spacing ?? 6) }, children);
        break;
      case "Text": {
        const t = Text(str("text"));
        if (props.font)
          t.font(String(props.font));
        if (props.color)
          t.color(String(props.color));
        view = t;
        break;
      }
      case "Row":
        view = Row({ title: str("title"), subtitle: props.subtitle == null ? undefined : str("subtitle"), symbol: props.symbol == null ? undefined : str("symbol"), tint: props.tint == null ? undefined : str("tint") });
        break;
      case "Button":
        view = Button(str("label"), () => run(el.on?.press, s, scope));
        break;
      case "TextField": {
        const binds = bound(props.value, scope) !== null;
        const write = (t) => {
          const to = bound(props.value, scope);
          if (to)
            s.set(to, t);
        };
        view = TextField(str("value"), {
          placeholder: props.placeholder == null ? undefined : String(props.placeholder),
          onEdit: binds ? write : undefined,
          onSubmit: (t) => {
            write(t);
            run(el.on?.submit, s, scope);
          }
        });
        break;
      }
      case "Toggle": {
        const binds = bound(props.checked, scope) !== null;
        const write = (on) => {
          const to = bound(props.checked, scope);
          if (to)
            s.set(to, on);
        };
        view = Toggle(() => !!live("checked")(), { label: props.label == null ? undefined : str("label"), onChange: binds ? write : undefined });
        break;
      }
      case "Badge":
        view = Badge(str("text"), () => String(live("tone")() ?? "secondary"));
        break;
      case "ProgressView":
        view = ProgressView(() => Number(live("value")() ?? 0));
        break;
      case "EmptyState":
        view = EmptyState({ title: str("title"), message: props.message == null ? undefined : str("message"), symbol: props.symbol == null ? undefined : str("symbol") });
        break;
      case "Divider":
        view = Divider();
        break;
      default:
        view = Spacer();
    }
    if (el.visible === undefined)
      return view;
    const shown = computed(() => evaluate(el.visible, s, scope));
    return VStack({ spacing: 0 }, [() => shown() ? view : null]);
  }
  function render(spec, state) {
    const issues = check(spec);
    if (issues.length)
      return EmptyState({ title: "This widget can't draw", message: issues.slice(0, 3).join("; "), symbol: "exclamationmark.triangle" });
    return draw(spec, spec.root, state ?? createState(spec.state ?? {}));
  }
  var PINNED = "pinned";
  var stateKey = (id) => `state:${id}`;
  function stored(spec, id) {
    const s = createState(spec.state ?? {}, (next) => cmux.storage.set(stateKey(id), next));
    cmux.storage.get(stateKey(id)).then((saved) => {
      if (isObj(saved))
        s.set("", saved);
    });
    return s;
  }
  var renderCard = chatWidget((context) => {
    const spec = context.props?.spec;
    const issues = check(spec);
    const view = render(spec, issues.length ? null : stored(spec, context.widget.key));
    if (issues.length)
      return view;
    return VStack({ spacing: 4 }, [
      view,
      HStack([Spacer(), Button("Pin to sidebar", () => {
        cmux.storage.set(PINNED, spec);
        setPinned(spec);
        cmux.toast({ title: "Pinned to the sidebar" });
      })])
    ]);
  });
  var [pinned, setPinned] = signal(null);
  var pinnedLoaded = false;
  var renderSection = section(() => {
    if (!pinnedLoaded) {
      pinnedLoaded = true;
      cmux.storage.get(PINNED).then((saved) => {
        if (!check(saved).length)
          setPinned(saved);
      });
    }
    return VStack([
      () => {
        const spec = pinned() ?? todo_default;
        return check(spec).length ? Text("No widget yet") : render(spec, stored(spec, pinned() ? PINNED : "todo"));
      }
    ]);
  });
  globalThis.__cmuxAppExports = { ...exports_main };
})();
