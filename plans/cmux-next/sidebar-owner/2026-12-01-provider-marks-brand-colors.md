- 2026-12-01 (lane/provider-icon-colors-swift): sidebar rows (workspace status glyph, item rows, the tab hover
  card, Priority rows) draw an agent's mark in its owner's colors (`AgentBrandCatalog.brandImage`, light or dark
  for the appearance), not the mono template tinted to the text colour. Leo, verbatim: "i didnt tell you to white
  out the anthropic symbol, so dont white out the antigravity symbol". The menu bar chat rows, palette and rail
  follow the same rule. Regression: `ProviderMarkColorsTests` (every catalog mark on light and dark; fails on a
  template or a flat tint).
