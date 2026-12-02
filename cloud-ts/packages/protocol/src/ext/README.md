# Protocol extensions

One file per namespace (`<ns>.ts`), owned by one workstream. It exports the `ns` string and the typed
bodies of its `Ext` messages (`{ op: "ext", ns, type, id?, body }`). Never edit `../index.ts` to add an
area: add a file here and re-export it from `index.ts` in this folder (one line per namespace).
