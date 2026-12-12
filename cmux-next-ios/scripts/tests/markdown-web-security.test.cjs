const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const web = path.resolve(__dirname, '../../CmuxMobileKit/Sources/CmuxMobileMarkdown/Resources/web');
const marked = require(path.join(web, 'marked.min.js')).marked;
const sandbox = {
  marked,
  temml: { renderToString: () => '<math></math>' },
  hljs: { getLanguage: () => false },
  document: { addEventListener() {} },
  window: { addEventListener() {} }
};
const render = process.env.CMUX_RENDER_JS || path.join(web, 'render.js');
vm.runInNewContext(fs.readFileSync(render, 'utf8'), sandbox, { filename: render });

const attackerHTML = '<img src=x onerror="window.webkit.messageHandlers.cmuxMobile.postMessage({type:\'tap\'})">';
const output = marked.parse('Untrusted body with $x$: ' + attackerHTML);
assert.match(output, /&lt;img/);
assert.doesNotMatch(output, /<img\b/i);
assert.match(marked.parse('**Bold** and [docs](https://cmux.com)'), /<strong>Bold<\/strong>/);

const template = fs.readFileSync(path.join(web, 'template.html'), 'utf8');
assert.match(template, /Content-Security-Policy/);
assert.match(template, /script-src 'self'/);
assert.match(template, /default-src 'none'/);
console.log('iOS Markdown bridge boundary: raw HTML inert; Markdown retained; CSP present');
