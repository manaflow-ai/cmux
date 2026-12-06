import{r as e}from"./rolldown-runtime.mjs";import{A as t,E as n,d as r}from"./vendor.mjs";import{h as i,m as a,s as o}from"./diff-vendor.mjs";import{i as s,n as c,r as l,t as u}from"./diffTheme.mjs";var d=r(),f=e(t(),1),p=n();function m(){let e=document.documentElement.dataset.theme;return e===`light`||e===`dark`?e:typeof matchMedia==`function`&&matchMedia(`(prefers-color-scheme: light)`).matches?`light`:`dark`}var h=`${l}
:host {
  --diffs-dark-bg: transparent;
  --diffs-light-bg: transparent;
  --diffs-font-size: var(--text-detail);
  --diffs-line-height: 18px;
  --diffs-font-family: var(--font-mono, ui-monospace, monospace);
  background: transparent;
}`;function g(e){let t=(0,d.c)(10),{patch:n}=e;s();let[r,l]=(0,f.useState)(m),g,_;t[0]===Symbol.for(`react.memo_cache_sentinel`)?(g=()=>{let e=new MutationObserver(()=>l(m()));return e.observe(document.documentElement,{attributes:!0,attributeFilter:[`data-theme`]}),()=>e.disconnect()},_=[],t[0]=g,t[1]=_):(g=t[0],_=t[1]),(0,f.useEffect)(g,_);let v;t[2]===n?v=t[3]:(v=a(i(n),`text`),t[2]=n,t[3]=v);let y=v,b;t[4]===Symbol.for(`react.memo_cache_sentinel`)?(b={dark:u,light:c},t[4]=b):b=t[4];let x;t[5]===r?x=t[6]:(x={theme:b,themeType:r,diffStyle:`unified`,diffIndicators:`bars`,hunkSeparators:`line-info`,lineDiffType:`none`,overflow:`scroll`,preferredHighlighter:`shiki-js`,disableFileHeader:!0,unsafeCSS:h},t[5]=r,t[6]=x);let S=x,C;return t[7]!==y||t[8]!==S?(C=(0,p.jsx)(o,{fileDiff:y,options:S}),t[7]=y,t[8]=S,t[9]=C):C=t[9],C}export{g as GitHubFileDiff};