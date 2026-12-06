var e=2e3;function t(e){if(e.length>2e5)return!1;let t=1;for(let n=e.indexOf(`
`);n>=0;n=e.indexOf(`
`,n+1))if(++t>2e3)return!1;return!0}export{t as n,e as t};