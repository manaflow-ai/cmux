function H(t){if(t.length>2e5)return!1;let n=1;for(let e=t.indexOf(`
`);e>=0;e=t.indexOf(`
`,e+1))if(++n>2e3)return!1;return!0}export{H as a};
