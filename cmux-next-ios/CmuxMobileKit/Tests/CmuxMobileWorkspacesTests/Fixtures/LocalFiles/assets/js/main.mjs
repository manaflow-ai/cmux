import { dep } from './dep.mjs';
__checks.push('module-ran');
if (dep === 'dep ok') __checks.push('static-import');
import('./lazy.mjs').then(m => { if (m.default() === 'lazy ok') __checks.push('dynamic-import'); }, () => {});
fetch(new URL('../data/b.json', import.meta.url)).then(r => r.json())
  .then(j => { if (j.ok === true) __checks.push('import-meta-url-json');
               document.getElementById('out').textContent = 'module ran'; }, () => {});
