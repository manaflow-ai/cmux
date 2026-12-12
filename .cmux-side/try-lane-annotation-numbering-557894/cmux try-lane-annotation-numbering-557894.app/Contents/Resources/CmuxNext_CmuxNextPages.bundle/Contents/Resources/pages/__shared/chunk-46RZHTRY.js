var e=/(?:^|\n)(?:[ \t]*(?:>(?:[ \t]|$)|[-*+][ \t]+\S|\d+[.)][ \t]+\S|```)|#{1,6}[ \t]+\S)/,r=/`[^`\n]+`|\*\*[^*\s](?:[^*\n]*[^*\s])?\*\*|!?\[[^[\]\n]+\]\((?:[^()\s]|\([^()\s]*\))+\)|!\[\]\((?:[^()\s]|\([^()\s]*\))+\)/,i=/^[ \t]*(?:\|[ \t]*)?:?-{2,}:?[ \t]*(?:\|[ \t]*:?-{2,}:?[ \t]*)*(?:\|[ \t]*)?$/;function l(s){if(!s.includes("|")||!s.includes("--"))return!1;let n=s.split(`
`);for(let t=1;t<n.length;t++)if(n[t].includes("|")&&n[t-1].includes("|")&&i.test(n[t]))return!0;return!1}function o(s){let n=s.includes("\r")?s.replace(/\r\n?/g,`
`):s;return e.test(n)||r.test(n)||l(n)}export{o as a};
