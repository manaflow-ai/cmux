import{a as G,f as A,j as N,o as Y,p as B,q as D,r as J,s as Q,t as V,u as Z}from"./chunk-VJ4EEUGF.js";var u=globalThis.__paneChunks["chunks/chunk-O267AM5P.js"],re=u.a,ie=u.b,ce=u.c,z=u.d,de=u.e,le=u.f;var d=globalThis.__paneChunks["chunks/chunk-AGUTHYXR.js"],H=d.a,ue=d.b,he=d.c,fe=d.d,_e=d.e,me=d.f,ge=d.g,be=d.h;var X=globalThis.__paneChunks["chunks/chunk-6C6LXWC3.js"],$=X.a;var P=globalThis.__paneChunks["chunks/chunk-ESKCFI6F.js"],R=P.a,xe=P.b;var S=globalThis.__paneChunks["chunks/chunk-ORJLERH4.js"],we=S.a,Ce=S.b,Re=S.c,j=S.d;R();var ee=20,te=`${J}
:host {
  --diffs-dark-bg: transparent;
  --diffs-light-bg: transparent;
  --diffs-font-family: var(--cv-mono, var(--cmux-diff-code-font-family, "SF Mono", ui-monospace, Menlo, monospace));
  --diffs-font-size: var(--cv-codeblock-size, 12px);
  --diffs-line-height: var(--cv-codeblock-line-height, ${ee}px);
  background: transparent;
}
[data-line] > span { top: 0; }
pre, code, [data-code], [data-content], [data-line] { background: transparent !important; --diffs-line-bg: transparent; }
/* Pierre keeps a strip for its horizontal scrollbar under the lines at all times
   (--diffs-scrollbar-gutter: 6px in WebKit, 0 where scrollbars overlay). It hangs into the card's
   bottom padding instead, so the card is as tall as its lines in every engine, as the plain card
   it replaces is (StreamingCode.tsx), and the text under a closing fence does not move. */
pre[data-file] { display: flow-root; }
[data-code] { margin-bottom: calc(-1 * var(--diffs-scrollbar-gutter, 0px)); }
/* With a look that sets --cv-code-edge-fade (conversation.css :root, style-tokens.json), a line
   running past the card's right edge fades out there while more of it lies past (sideways.ts,
   HighlightedCode.tsx watches the box), never a hard cut that reads as the line's end (a 720px
   column, examples/looks/paper). With none, --cv-code-edge-mask is unset and the edge stays hard. */
[data-code][${z}] { mask-image: var(--cv-code-edge-mask); }
`,Fe=`${te}
[data-line="1"] { padding-inline-end: var(--cv-code-corner-reserve, 0px); }
`;R();var ae=j(H(),1),i=j($(),1);R();var E=new Set,_;function F(){return typeof document<"u"&&document.documentElement.dataset.cmuxHighlightWorker==="failed"}function ne(o){return E.add(o),!_&&typeof document<"u"&&typeof MutationObserver<"u"&&(_=new MutationObserver(()=>{for(let a of E)a()}),_.observe(document.documentElement,{attributes:!0,attributeFilter:["data-cmux-highlight-worker"]})),()=>{E.delete(o),E.size||(_?.disconnect(),_=void 0)}}var I=()=>document.documentElement.dataset.theme==="light"?"light":"dark";function Oe(o,a,r,l,O){let e=(0,ae.c)(35),p=O===void 0?!1:O,T=(0,i.useRef)(null),L=(0,i.useRef)(void 0),n=Z("word-alt",A(a)?a:"text"),K=(0,i.useSyncExternalStore)(ne,F,se),[W,m]=(0,i.useState)(!1),s=`snippet-${(0,i.useId)()}`,[q,M]=(0,i.useState)(!1),t=!!n?.isWorkingPool()&&!K&&!q,g;e[0]!==s||e[1]!==M?(g=()=>V(s,()=>M(!0)),e[0]=s,e[1]=M,e[2]=g):g=e[2];let b;e[3]!==s?(b=[s],e[3]=s,e[4]=b):b=e[4],(0,i.useLayoutEffect)(g,b);let v;e[5]!==n||e[6]!==m||e[7]!==r||e[8]!==t?(v=()=>{let h=T.current;if(!h||!t||F()||!n?.isWorkingPool())return;m(!1),D();let c=new N({theme:{dark:Y,light:B},themeType:I(),disableFileHeader:!0,disableLineNumbers:!0,overflow:"scroll",unsafeCSS:r,tokenizeMaxLineLength:2e3,onPostRender:(C,oe,U)=>{U!=="unmount"&&C.shadowRoot?.querySelector("[data-line]")&&m(!0)}},n,!0);L.current=c;let f=new MutationObserver(()=>c.setThemeType(I()));return f.observe(document.documentElement,{attributes:!0,attributeFilter:["data-theme"]}),()=>{f.disconnect(),L.current=void 0,c.cleanUp(),h.shadowRoot?.replaceChildren()}},e[5]=n,e[6]=m,e[7]=r,e[8]=t,e[9]=v):v=e[9];let k;e[10]!==a||e[11]!==n||e[12]!==r||e[13]!==t?(k=[a,r,n,t],e[10]=a,e[11]=n,e[12]=r,e[13]=t,e[14]=k):k=e[14],(0,i.useLayoutEffect)(v,k);let x;e[15]!==o||e[16]!==a||e[17]!==s||e[18]!==p||e[19]!==n||e[20]!==t||e[21]!==l?(x=()=>{let h=T.current,c=L.current;if(!h||!c||!t||F()||!n?.isWorkingPool())return;c.setOptions({...c.options,overflow:l?"wrap":"scroll"});let f=A(a)?a:"text",C=Q(o,f,p);c.render({fileContainer:h,file:{name:s,contents:o,lang:f,...C?{cacheKey:C}:{}}})},e[15]=o,e[16]=a,e[17]=s,e[18]=p,e[19]=n,e[20]=t,e[21]=l,e[22]=x):x=e[22];let y;e[23]!==o||e[24]!==a||e[25]!==s||e[26]!==p||e[27]!==n||e[28]!==r||e[29]!==t||e[30]!==l?(y=[o,a,r,n,l,s,t,p],e[23]=o,e[24]=a,e[25]=s,e[26]=p,e[27]=n,e[28]=r,e[29]=t,e[30]=l,e[31]=y):y=e[31],(0,i.useLayoutEffect)(x,y);let w;return e[32]!==W||e[33]!==t?(w={host:T,painted:W,workerAvailable:t},e[32]=W,e[33]=t,e[34]=w):w=e[34],w}function se(){return!1}var ze=G;export{te as a,Fe as b,Oe as c,ze as d};
