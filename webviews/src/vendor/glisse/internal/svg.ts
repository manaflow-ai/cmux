// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

const SVG = "http://www.w3.org/2000/svg";

let defs: SVGDefsElement | undefined;

export function svg(name: string, attributes: Record<string, string | number>): SVGElement {
  const element = document.createElementNS(SVG, name);
  for (const [key, value] of Object.entries(attributes)) element.setAttribute(key, String(value));
  return element;
}

/** The page's one hidden `<defs>`, where every filter lives. */
export function container(): SVGDefsElement {
  if (defs?.isConnected) return defs;
  const root = svg("svg", { width: 0, height: 0, "aria-hidden": "true" });
  root.style.cssText = "position:absolute;pointer-events:none";
  defs = svg("defs", {}) as SVGDefsElement;
  root.append(defs);
  document.body.append(root);
  return defs;
}
