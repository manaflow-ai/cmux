package dev.cmux.android

/**
 * Projection of the existing Ghostty VT WebAssembly ABI bundled by the app.
 * Ghostty owns the terminal state. The document contains no HTML from
 * the shell, cannot navigate or fetch, and has no access to browser storage.
 */
internal val terminalGhosttyPage = """
<!doctype html><html><head><meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none';script-src 'unsafe-inline' 'wasm-unsafe-eval';style-src 'unsafe-inline';base-uri 'none';form-action 'none'">
<meta name="viewport" content="width=device-width, initial-scale=1.0, minimum-scale=1.0, maximum-scale=1.0">
<style>
* {box-sizing:border-box}
html {background:#000;color:#e6e6e6;overflow-anchor:none}
body {margin:0;padding:4px 6px;font:12px/16px monospace;
      font-variant-ligatures:none;letter-spacing:0;overflow-anchor:none}
#rows{white-space:pre;overflow:clip}
#grid-note{position:fixed;pointer-events:none;user-select:none;white-space:nowrap;opacity:.8;
  font:12px/15px system-ui;overflow:hidden;text-overflow:ellipsis;max-width:calc(100vw - 12px)}
#grid-note.corner{right:6px;border:1px solid #80808066;border-radius:6px;padding:2px 6px}
#grid-note.letterbox{left:6px}
#rows>div {height:var(--row);line-height:var(--row)}
#measure {position:absolute;visibility:hidden;top:0;left:0}
::selection {background:var(--vt-selection-background,#025ac8);color:var(--vt-selection-foreground,white)}
mark {background:#ffe065;color:#171717}
</style></head><body><span id="measure">0000000000</span><main id="rows" role="log" aria-label="Terminal output"></main>
<div id="grid-note" hidden></div>
<script>
"use strict";
let binary, g, t, ptr, scratch, chars, cols, rows, rowHeight, viewCols, viewRows;
let alt=false, follows=true, visibleCursor=false, cursorX=0, cursorY=0, lastCount=0;
let main=document.getElementById("rows"), measure=document.getElementById("measure");
let light=false, prediction=null, dirty=false, historyRows=0, pendingRestore=null;
let eraseTail="", historyInvalidated=false;
let holdSelection=false, resetAfterSelection=false, snapshot=[], mark=null, previousTop=0, touch=null, selectionTimer=0, pinch=null;
const inputLimit=65536, maxHistory=10000;
let contentChanged=false, hyperlinks;
function encode(bytes) {
  let s="";
  for(let i=0;i<bytes.length;i+=4096) s+=String.fromCharCode(...bytes.subarray(i,i+4096));
  return btoa(s);
}
function binaryBytes(raw) {return Uint8Array.from(raw, c=>c.charCodeAt(0))}
function decode(data) {return binaryBytes(atob(data))}
function input(bytes) {if(bytes.length) Phone.keys(encode(bytes))}
let canvasBackground="#000",fallbackBackground="#000",paint;
// Repaint spans in place, including scrollback. Preserve the text nodes
// underlying the selection, Ghostty's grid, queued output and shell session.
function applyHostTheme(theme){
  const style=document.documentElement.style;
  canvasBackground=theme?.background||fallbackBackground;
  const foreground=theme?.foreground||(light?"#18181a":"#e6e6e6");
  style.background=canvasBackground;
  style.color=foreground;
  paint=terminalColors.create(theme||{},foreground,canvasBackground);
  for(const row of snapshot)for(const span of row.div.children)span.style.cssText=paint(span.vtPaint);
  if(geometry?.hint && !geometry.box)gridNote.style.backgroundColor=canvasBackground;
}
function init(wasm,size,isLight,family,background,hostTheme) {
  try {
    binary=new WebAssembly.Module(decode(wasm));
    light=isLight;
    fallbackBackground=background || (light?"#fff":"#000");
    applyHostTheme(hostTheme);
    document.body.style.fontFamily=family+",monospace";
    document.body.style.fontSize=size+"px";
    rowHeight=Math.ceil(size*1.31);
    document.body.style.setProperty("--row",rowHeight+"px");
    document.body.style.lineHeight=rowHeight+"px";
    new ResizeObserver(resize).observe(document.documentElement);
    window.addEventListener("resize",resize);
    window.visualViewport?.addEventListener("resize",resize);
    resize();
    // A newly mounted WebView can still be waiting for its first layout.
    // Measure again on that frame if there is no terminal grid yet.
    if(!t)requestAnimationFrame(()=>{if(!t)resize()});
  } catch(e){Phone.failed()}
}
function zoomBy(amount) {
  const current=parseFloat(document.body.style.fontSize);
  const size=amount===0?12:Math.max(9,Math.min(32,current+amount));
  if(size===current)return;
  document.body.style.fontSize=size+"px";
  rowHeight=Math.ceil(size*1.31);
  document.body.style.setProperty("--row",rowHeight+"px");
  document.body.style.lineHeight=rowHeight+"px";
  resize();
  schedule();
}
let pageWidth=0,pageHeight=0,cellWidth=0,cellHeight=0;
let phoneWidth=0,phoneHeight=0;
function phoneBounds(px,py){
  if(!(px>0 && py>0))return;
  phoneWidth=px;phoneHeight=py;
  if(binary && rowHeight)resize();
}
function resize(){
  // A wide replay expands the scrollable document. Keep the phone claim
  // tied to the visible WebView, including when the keyboard changes height.
  if(!binary || !rowHeight)return;
  const scale=window.devicePixelRatio || 1;
  const w=Math.ceil(phoneWidth/scale || window.visualViewport?.width || innerWidth);
  const h=Math.ceil(phoneHeight/scale || window.visualViewport?.height || innerHeight);
  const width=measure.getBoundingClientRect().width/10;
  if(width<=0 || h<20 || w<25)return;
  if(pageWidth===w && pageHeight===h && cellWidth===width && cellHeight===rowHeight)return;
  pageWidth=w;pageHeight=h;cellWidth=width;cellHeight=rowHeight;
  const c=Math.max(2,Math.floor((w-12)/width)),r=Math.max(2,Math.floor((h-8)/rowHeight));
  const changed=viewCols!==c || viewRows!==r;
  viewCols=c;viewRows=r;geometry=null;
  if(!t)reset(c,r);
  if(snapshot.length){
    placeGrid();
    if(follows && !alt && !holdSelection)moveBottom();
  }
  if(changed)Phone.size(c,r);
}
// Only the VT's committed replay determines the host grid. The measured
// viewport stays independent, including when a wide surface overflows it.
const gridNote=document.getElementById("grid-note");
let hostInfo={}, priorClaim="", geometry=null, rowShift=0;
let lastShellPan=0,lastTUIPan=0, switched=false,writing=false;
function hostContext(info){
  if(info.claim!==hostInfo.claim)priorClaim=hostInfo.claim || "";
  hostInfo=info;
  geometry=null;
  if(snapshot.length && !writing){
    placeGrid();
    if(follows && !alt && !holdSelection)moveBottom();
  }
}
function layoutGrid(c,r,w,h,cell,line,own){
  const visible=Math.max(2,Math.floor((h-8)/line));
  const width=Math.max(0,w-12);
  return {cell,width,visible,maxPan:Math.max(0,c*cell-width),
    box:!own && r<visible?h-8-r*line:0,
    hint:!own && (c!==Math.max(2,Math.floor(width/cell)) || r!==visible)};
}
function panToColumn(layout,col,x){
  const clamp=v=>Math.min(layout.maxPan,Math.max(0,v));
  const pan=clamp(x), margin=4;
  const left=(col-margin)*layout.cell, right=(col+1+margin)*layout.cell;
  if(left<pan)return clamp(left);
  if(right>pan+layout.width)return clamp(right-layout.width);
  return pan;
}
function shiftToRow(total,visible,row,shift){
  const clamp=v=>Math.min(Math.max(0,total-visible),Math.max(0,v));
  const top=clamp(shift);
  if(row==null)return top;
  return clamp(Math.max(Math.min(top,row),row-visible+1));
}
function positionNote(){
  if(!geometry?.hint || !geometry.box)return;
  // On the primary screen the note scrolls out with the last output row.
  const y=4+(historyRows+rows)*rowHeight-scrollY+Math.min(8,Math.max(0,(geometry.box-15)/2));
  gridNote.style.top=y+"px";
  gridNote.hidden=y<0 || y+15>geometry.height;
}
function placeGrid(){
  if(!cellWidth || !snapshot.length || writing)return;
  if(!geometry || geometry.cols!==cols || geometry.rows!==rows || geometry.alt!==alt){
    const size=cols+"×"+rows, current=hostInfo.grid===size;
    const owner=current?hostInfo.owner:null;
    const own=hostInfo.claim===size || (current && hostInfo.self) || (!owner && priorClaim===size);
    geometry={...layoutGrid(cols,rows,pageWidth,pageHeight,cellWidth,rowHeight,own),
      cols,rows,alt,height:pageHeight};
    // Ghostty is never resized to fit. WebView tiles wide rows, so there
    // is no Metal texture-width cap. Native horizontal scrolling owns pan.
    document.body.style.minWidth=Math.ceil(cols*cellWidth+12)+"px";
    main.style.touchAction=alt?"pan-x":"auto";
    const bottom=alt && rows>viewRows?pageHeight-8-viewRows*rowHeight:geometry.box;
    document.body.style.paddingBottom=(4+bottom)+"px";
    gridNote.hidden=!geometry.hint;
    if(geometry.hint){
      const full=size+" · set by "+(owner || "another device");
      gridNote.textContent=geometry.box?full:size;
      gridNote.setAttribute("aria-label",full);
      gridNote.className=geometry.box?"letterbox":"corner";
      gridNote.style.top="4px";
      gridNote.style.backgroundColor=geometry.box?"transparent":canvasBackground;
    }
  }
  if(alt){
    rowShift=shiftToRow(rows,viewRows,cursorY,rowShift);
    const y=rowShift*rowHeight;
    if(switched)window.scrollTo(lastTUIPan,y);
    else moveVertically(y);
    if(switched)Phone.scrolled(false);
  }else if(switched){
    rowShift=0;
    window.scrollTo(lastShellPan,scrollY);
  }
  switched=false;
  positionNote();
}
function revealForInput(){
  if(!geometry || holdSelection)return;
  // The iOS input callback reveals the current column once. A later PTY
  // frame might be unrelated output or arrive after a reader has panned.
  const x=visibleCursor?panToColumn(geometry,cursorX,scrollX):scrollX;
  if(!alt){follows=true;pendingRestore=null;Phone.scrolled(false)}
  window.scrollTo(x,alt?scrollY:document.documentElement.scrollHeight);
}
function reset(c,r,preserveModes=false){
  // A resized hybrid keyframe starts a fresh screen. Read the actual VT, which
  // can be ahead of the DOM, including after an alternate-screen resume.
  let restore="";
  if(preserveModes && t){
    if(g.ghostty_terminal_is_alternate_screen(t))restore+="\x1b[?1049h";
    // AGENT_INPUT_MODES in cmux-tui-core's agent_cli_hybrid.rs.
    for(const mode of [1,1000,1002,1003,1004,1005,1006,1015,2004]){
      if(g.ghostty_terminal_get_mode(t,mode,0))restore+="\x1b[?"+mode+"h";
    }
  }
  if(preserveModes)pendingRestore=null;
  else if(!follows && snapshot.length)pendingRestore={
    index:Math.floor(scrollY/rowHeight), total:snapshot.length, fraction:scrollY%rowHeight
  };
  // The bundled allocator can leave old text in the blank cells of a replacement
  // grid. Share the compiled module but start each replay with zeroed linear memory.
  g=new WebAssembly.Instance(binary,{env:{log(){}}}).exports;
  scratch=g.ghostty_wasm_alloc_u8_array(inputLimit);
  chars=g.ghostty_wasm_alloc_u8_array(64*4);
  ptr=g.ghostty_wasm_alloc_u8_array(262144*16);
  if(!scratch || !chars || !ptr) throw Error();
  // TerminalConfig is read during construction. The default scrollback only
  // retains about 1,000 rows, less than one history request.
  new Uint8Array(g.memory.buffer,scratch,80).fill(0);
  new DataView(g.memory.buffer).setUint32(scratch,16*1024*1024,true);
  t=g.ghostty_terminal_new_with_config(c,r,scratch);
  if(!t)throw Error();
  cols=c; rows=r; historyRows=0; lastCount=0; prediction=null; mark=null;
  eraseTail=""; historyInvalidated=false;
  snapshot=[]; follows=true; holdSelection=false;
  hyperlinks=oscLinks();
  if(restore){
    const modes=new TextEncoder().encode(restore);
    new Uint8Array(g.memory.buffer,scratch,modes.length).set(modes);
    g.ghostty_terminal_write(t,scratch,modes.length);
  }
}
function localResize(c,r) {
  if(!t || (cols===c && rows===r))return;
  if(holdSelection || !getSelection().isCollapsed)releaseSelection();
  cols=c;rows=r;
  g.ghostty_terminal_resize(t,c,r);
  contentChanged=true;
  snapshot=[];
  schedule();
}
function write(data,c,r,replay,last,preserveModes=false){
  try {
    writing=!last;
    if(replay){
      if(holdSelection || !getSelection().isCollapsed)releaseSelection();
      reset(c,r,preserveModes);
    }
    // After the Mac's ED 3 the history can refill before the next paint.
    // A matching byte sequence only invalidates the row cache. Ghostty
    // still decides what to erase, including when the sequence is split.
    const raw=atob(data), bytes=binaryBytes(raw);
    const fragment=eraseTail+raw;
    if(fragment.includes("\x1b[3J"))historyInvalidated=true;
    eraseTail=fragment.slice(-3);
    hyperlinks.observe(bytes);
    contentChanged=true;
    for(let i=0;i<bytes.length;i+=inputLimit) {
      let block=bytes.subarray(i,i+inputLimit);
      new Uint8Array(g.memory.buffer,scratch,block.length).set(block);
      g.ghostty_terminal_write(t,scratch,block.length);
    }
    if(last) schedule();
    return true;
  } catch(e){Phone.failed();return false}
}
function schedule(){
  if(dirty)return;
  dirty=true;
  requestAnimationFrame(()=>{dirty=false; try{draw()}catch(e){Phone.failed()}});
}
// Keep vertical follow independent of WebView's horizontal compositor
// scroll. In particular, a letterboxed shell has no scroll to apply.
function moveVertically(y){
  if(Math.abs(scrollY-y)>.5)window.scrollTo({top:y});
}
function moveBottom() {
  follows=true;
  moveVertically(Math.max(0,document.documentElement.scrollHeight-innerHeight));
  Phone.scrolled(false);
}
function nearBottom(){
  return document.documentElement.scrollHeight-innerHeight-scrollY<Math.max(2,rowHeight*0.7)
}
window.addEventListener("scroll",()=>{
  if(!t)return;
  positionNote();
  if(alt)return;
  follows=nearBottom();Phone.scrolled(!follows);
  if(!holdSelection && !follows && scrollY<=rowHeight && previousTop>scrollY)Phone.older();
  previousTop=scrollY;
},{passive:true});
// This Ghostty ABI exposes a cell's hyperlink flag but not its URI. Keep only
// bounded, unambiguous OSC 8 label/URI pairs and require Ghostty to mark every
// cell of the exact label. The URI is never inserted in the document.
function oscLinks(){
  const decoder=new TextDecoder("utf-8");
  const labels=new Map();
  let state="",command="",target=null,label="",remaining=512*1024,disabled=false;
  function finish(){
    if(target!==null && label){
      if(labels.has(label)){
        if(labels.get(label)!==target)labels.set(label,null);
      }else{
        remaining-=label.length+target.length;
        // Do not evict one of two conflicting labels and redirect its old cells.
        if(remaining<0 || labels.size>=4096){labels.clear();disabled=true}
        else labels.set(label,target);
      }
    }
    target=null;label="";
  }
  function osc(){
    if(command.startsWith("8;")){
      finish();
      const separator=command.indexOf(";",2);
      if(separator>=0){
        const uri=command.slice(separator+1).trim();
        if(uri)target=uri.length<=8192 && /^(?:https?|file):\/\//i.test(uri) &&
          !/[\u0000-\u001f\u007f-\u009f\ufffd]/.test(uri) ? uri : "";
      }
    }
    state="";command="";
  }
  function observe(bytes){
    if(disabled)return;
    if(!state && target===null && !bytes.includes(27))return;
    const chunk=decoder.decode(bytes,{stream:true});
    for(const c of chunk){
      if(state==="osc"){
        if(c==="\x07"){osc();continue}
        if(c==="\x1b"){state="end";continue}
        if(command.length<12288)command+=c;
        else {state="ignore";target=null;label=""}
      }else if(state==="end"){
        if(c==="\\")osc();
        else {state="";target=null;label=""}
      }else if(state==="ignore"){
        if(c==="\x07")state="";
        if(c==="\x1b")state="ignoreEnd";
      }else if(state==="ignoreEnd"){
        state=c==="\\"?"":"ignore";
      }else if(state==="esc"){
        if(c==="]"){command="";state="osc"}
        else if(c==="[")state="csi";
        else {state="";target=null;label=""}
      }else if(state==="csi"){
        if(c>="@" && c<="~"){
          if(c!=="m"){target=null;label=""}
          state="";
        }
      }else if(c==="\x1b")state="esc";
      else if(target!==null){
        if(c<" " || label.length>=8192){target=null;label=""}
        else label+=c;
      }
      if(disabled)break;
    }
  }
  function destination(labelText){
    if(disabled || target!==null && labelText===label)return null;
    return labels.get(labelText) || null;
  }
  return {observe,destination};
}
// Resolve links with the same boundaries as iOS TerminalLinkFinder. The
// terminal rows are cell text, not HTML, so this parser is intentionally ASCII
// based and returns only a bounded address to the Kotlin bridge.
function linkCharacter(c){
  return !!c && (/[A-Za-z0-9]/.test(c) || "-._~:/?#[]@!$&'()*+,;=%".includes(c));
}
function hostCharacter(c){return !!c && /[A-Za-z0-9._-]/.test(c)}
function hasPrefix(value,start,prefix){return value.slice(start,start+prefix.length).toLowerCase()===prefix}
function linkEnd(value,start){
  let end=start;
  while(end<value.length && end-start<=8192 && linkCharacter(value[end]))end++;
  if(end-start>8192)return start;
  // Sentence punctuation around a URL is prose. Keep punctuation the URL
  // opened, for example the closing ')' in Swift_(language).
  while(end>start && ".,;:!?\'\"".includes(value[end-1]))end--;
  if(end>start && value[end-1]===")"){
    const body=value.slice(start,end);
    const open=(body.match(/\(/g)||[]).length, close=(body.match(/\)/g)||[]).length;
    if(close>open)end--;
  }
  return end;
}
function schemeLink(value,start){
  const scheme=["https://","http://","file://"].find(x=>hasPrefix(value,start,x));
  if(!scheme)return null;
  const end=linkEnd(value,start), raw=value.slice(start,end);
  if(end<=start+scheme.length)return null;
  try{
    const parsed=new URL(raw);
    if(scheme==="file://")return parsed.pathname && parsed.pathname.length>1 ? {end,target:raw} : null;
    return parsed.hostname ? {end,target:raw} : null;
  }catch(_){return null}
}
function loopbackLink(value,start){
  if(start>0 && hostCharacter(value[start-1]))return null;
  const host=["localhost:","127.0.0.1:","0.0.0.0:","[::1]:"].find(x=>hasPrefix(value,start,x));
  if(!host || !/[0-9]/.test(value[start+host.length]||""))return null;
  const end=linkEnd(value,start), raw=value.slice(start,end);
  try{
    const parsed=new URL("http://"+raw);
    return parsed.hostname && !parsed.username && !parsed.password ? {end,target:"http://"+raw} : null;
  }catch(_){return null}
}
function pathLink(value,start){
  const home=value[start]==="~", slash=home?start+1:start;
  if(value[slash]!=="/" || value[slash+1]==="/" || slash+1>=value.length)return null;
  if(start>0 && !/\s/.test(value[start-1]) && !"([='\"".includes(value[start-1]))return null;
  const end=linkEnd(value,start), full=value.slice(start,end);
  let target=full;
  target=target.replace(/:\d+(?::\d+)?$/g,"");
  if(target.length<2)return null;
  const parts=target.slice(slash-start).split("/").filter(Boolean);
  if(parts.length<(home?1:2) || parts.some(part=>!/[A-Za-z0-9]/.test(part)))return null;
  return {end,target};
}
function textLinks(value){
  const found=[];
  for(let i=0;i<value.length;){
    const match=schemeLink(value,i)||loopbackLink(value,i)||pathLink(value,i);
    if(match){found.push({start:i,end:match.end,target:match.target});i=match.end}else i++;
  }
  return found;
}
function firstLinkWord(value){
  let i=0;
  while(i<value.length && (/\s/.test(value[i]) || "─━│▌⎿".includes(value[i])))i++;
  if(!linkCharacter(value[i]||""))return null;
  let end=i+1;while(end<value.length && linkCharacter(value[end]))end++;
  return {start:i,end};
}
function lastLinkWord(value){
  let end=value.length;
  while(end>0 && (/\s/.test(value[end-1]) || "─━│▌⎿".includes(value[end-1])))end--;
  if(!linkCharacter(value[end-1]||""))return null;
  let start=end-1;while(start>0 && linkCharacter(value[start-1]))start--;
  return {start,end};
}
function continuesLink(previous,next){
  const word=lastLinkWord(previous), first=firstLinkWord(next);
  if(!word || !first)return false;
  const endColumn=Math.max(0,Math.min(cols-1,word.end-1));
  if(endColumn>=cols-1)return true;
  if(endColumn>=cols-1-3 && /[\/?=%#&]/.test(next.slice(first.start,first.end)))return true;
  // Codex sometimes wraps after a slash or hyphen before the edge. Only join
  // a path-like continuation that would have crossed the grid edge.
  const tail=previous.slice(word.start,word.end), piece=next.slice(first.start,first.end);
  return /[\/-]$/.test(tail) && /[\/]|\.[A-Za-z0-9]/.test(piece) && endColumn+piece.length>=cols-1-3;
}
function logicalRows(row){
  let left=row,right=row;
  // Ghostty marks continuation rows. The preceding row's `wrap` is the
  // continuation bit used by the document snapshot.
  while(left>0 && row-left<32 && snapshot[left].wrap)left--;
  while(right+1<snapshot.length && right-row<32 && snapshot[right+1].wrap)right++;
  while(left>0 && row-left<32 && continuesLink(snapshot[left-1].text,snapshot[left].text))left--;
  while(right+1<snapshot.length && right-row<32 && continuesLink(snapshot[right].text,snapshot[right+1].text))right++;
  return [left,right];
}
// Resolve the selected point inside a logical line, including Ghostty soft
// wraps and program-broken URL rows. OSC 8 ranges are checked before printed
// URL text, matching TerminalSelectionLink's hyperlink precedence on iOS.
function linkAt(row,col,until=col+1,seen=null,cover=false){
  if(!snapshot[row])return null;
  const [left,right]=logicalRows(row);
  let line="",at,spanEnd,linked=[],segments=[];
  for(let i=left;i<=right;i++){
    const part=snapshot[i],value=part.text;
    // Programs can add indentation or a gutter on either side of a hard
    // wrap. Keep original cell offsets for the selection and skip the gutter
    // only when constructing the address.
    const from=i>left && !part.wrap ? firstLinkWord(value)?.start??0 : 0;
    const to=i<right && !snapshot[i+1].wrap ? lastLinkWord(value)?.end??value.length : value.length;
    const base=line.length-from;
    if(i===row){
      if(until<=from || col>=to || until<=col)return null;
      at=base+Math.max(col,from);spanEnd=base+Math.min(until,to);
    }
    if(cover)segments.push({y:i,base,from,to});
    for(const span of part.links||[]){
      const start=base+Math.max(from,span[0]),end=base+Math.min(to,span[1]);
      if(start>=end)continue;
      const last=linked[linked.length-1];
      if(last&&last[1]===start)last[1]=end;else linked.push([start,end]);
    }
    line+=value.slice(from,to);
  }
  const resolved=[];
  function result(start,end,target){
    if(!cover)return target;
    const point=offset=>{
      const segment=segments.find(s=>offset>=s.base+s.from && offset<s.base+s.to);
      return {y:segment.y,x:offset-segment.base};
    };
    return {anchor:point(start),head:point(end-1),target};
  }
  const overlaps=(start,end)=>at<end && spanEnd>start;
  for(const [start,end] of linked){
    if(!overlaps(start,end))continue;
    const target=hyperlinks.destination(line.slice(start,end));
    if(!target)continue;
    if(!seen)return result(start,end,target);
    seen.add(target);
    resolved.push([start,end]);
  }
  for(const match of textLinks(line)){
    if(!overlaps(match.start,match.end))continue;
    if(!seen)return result(match.start,match.end,match.target);
    // An OSC 8 range owns the same cells even when its label also resembles a URL.
    if(!resolved.some(([start,end])=>match.start<end&&match.end>start))seen.add(match.target);
  }
  return null;
}
// A finger often lands just above a path. Only blank cells can borrow
// the link immediately below or above. Text and punctuation keep their own hit.
function pressedLink(row,col){
  const covering=y=>linkAt(y,col,col+1,null,true);
  const hit=covering(row);
  if(hit || !/\s/.test(snapshot[row]?.text[col]||" "))return hit;
  return covering(row+1)||covering(row-1);
}
function domPoint(node,offset){
  if(!node || node.nodeType!==Node.TEXT_NODE)return null;
  let row=node.parentElement.parentElement;
  if(!row || row.parentElement!==main)return null;
  let column=offset;
  for(let part=node.parentElement.previousSibling;part;part=part.previousSibling)column+=part.textContent.length;
  return {y:Array.prototype.indexOf.call(main.children,row),x:column};
}
main.addEventListener("click",event=>{
  if(!event.isTrusted)return;
  if(terminalSelection.consumeTap())return;
  if(!getSelection().isCollapsed)return;
  const range=document.caretRangeFromPoint(event.clientX,event.clientY);
  const p=range && domPoint(range.startContainer,range.startOffset);
  const url=p && linkAt(p.y,p.x);
  if(url)Phone.link(url,true);else Phone.tap();
});
function distance(touches){
  return Math.hypot(touches[1].clientX-touches[0].clientX,touches[1].clientY-touches[0].clientY)
}
main.addEventListener("touchstart",event=>{
  pinch=event.touches.length===2
    ? {distance:distance(event.touches),size:parseFloat(document.body.style.fontSize)}:null;
  const p=event.touches[0];
  touch=alt && event.touches.length===1 && !holdSelection && getSelection().isCollapsed
    ? {x:p.clientX,y:p.clientY,drag:false}:null;
},{passive:true});
main.addEventListener("touchmove",event=>{
  if(pinch && event.touches.length===2 && pinch.distance>0) {
    event.preventDefault();
    const next=Math.round(pinch.size*distance(event.touches)/pinch.distance);
    const current=parseFloat(document.body.style.fontSize);
    if(next!==current)zoomBy(next-current);
    return;
  }
  if(!touch || !alt || event.touches.length!==1 || !getSelection().isCollapsed)return;
  const p=event.touches[0], dy=touch.y-p.clientY;
  if(!touch.drag && Math.abs(p.clientX-touch.x)>Math.abs(dy)){touch=null;return}
  if(!touch.drag && Math.abs(dy)<rowHeight*0.45)return;
  touch.drag=true;
  event.preventDefault();
  const steps=Math.min(16,Math.floor(Math.abs(dy)/rowHeight));
  for(let i=0;i<steps;i++){
    if(dy>0)terminalPress(75,0,0,"","G1tC");else terminalPress(78,0,0,"","G1tB");
  }
  touch.y-=Math.sign(dy)*steps*rowHeight;
},{passive:false});
document.addEventListener("selectionchange",()=>{
  clearTimeout(selectionTimer);
  if(holdSelection || !t)return;
  if(getSelection().isCollapsed){schedule();return}
  selectionTimer=setTimeout(()=>{
    const s=getSelection();
    if(s.isCollapsed || holdSelection)return;
    if(!s.rangeCount)return;
    const r=s.getRangeAt(0);
    const a=domPoint(r.startContainer,r.startOffset),b=domPoint(r.endContainer,r.endOffset);
    const url=a && b && terminalSelection.selectedLink(a,{y:b.y,x:b.x-1});
    if(url)Phone.link(url,false);
  },350);
});
function releaseSelection(){terminalSelection.clear()}
function glyph(view,o,y,x,old) {
  if(view[o+14]){
    const n=old?g.ghostty_terminal_get_scrollback_grapheme(t,y,x,chars,64):
                g.ghostty_render_state_get_grapheme(t,y,x,chars,64);
    if(n>0 && n<=64)return String.fromCodePoint(...new Uint32Array(g.memory.buffer,chars,n));
  }
  let code=view[o]+view[o+1]*256+view[o+2]*65536+view[o+3]*16777216;
  return code===0?" ":String.fromCodePoint(code);
}
function readRow(pointer,y,old,index){
  let view=new Uint8Array(g.memory.buffer,pointer,cols*16);
  let runs=[],text="",last=null,lastText="",links=[],printed=0;
  let cursor=!old && visibleCursor && y===cursorY;
  for(let x=0;x<cols;x++){
    const o=x*16;
    if(!view[o+11])continue;
    let value=glyph(view,o,y,x,old);
    let fg=view[o+4]*65536+view[o+5]*256+view[o+6];
    let bg=view[o+7]*65536+view[o+8]*256+view[o+9];
    let attr=view[o+10];
    if(cursor && prediction) {
      const p=prediction.glyphs.find(a=>x===cursorX+a[0]);
      if(p) {value=p[2]===2?" ":String.fromCodePoint(p[1]);if(p[2]===0)attr|=4}
    }
    if(attr&32)value=" ";
    if(cursor && x===cursorX+(prediction?prediction.caret:0))attr|=terminalColors.cursor;
    if((value.length>1 || value.charCodeAt(0)>127) && terminalColors.graphicGlyph.test(value))attr|=terminalColors.graphic;
    if(view[o+12]){
      const prev=links[links.length-1],end=text.length+value.length;
      if(prev && prev[1]===text.length)prev[1]=end;else links.push([text.length,end]);
    }
    if(mark && index>=mark[0] && index<=mark[3] &&
      (index!==mark[0] || text.length+value.length>mark[1]) &&
      (index!==mark[3] || text.length<mark[2]))attr|=terminalColors.search;
    if(!last || fg!==last.fg || bg!==last.bg || attr!==last.flags){
      if(lastText)runs.push([last,lastText]);
      last={fg,bg,flags:attr,key:fg+"/"+bg+"/"+attr};lastText="";
    }
    lastText+=value;text+=value;
    if(view[o] || view[o+1] || view[o+2] || view[o+3])printed=text.length;
  }
  if(lastText)runs.push([last,lastText]);
  const key=runs.map(r=>r[0].key+":"+r[1].length).join("|")+"/"+links.join(":");
  const current=snapshot[index];
  const trimmed=text.slice(0,Math.max(text.trimEnd().length,links.length?links[links.length-1][1]:0));
  const soft=text.slice(0,Math.max(trimmed.length,printed));
  if(current && current.text===trimmed && current.soft===soft && current.key===key)return current;
  const div=document.createElement("div");
  for(let run of runs){
    const span=document.createElement("span");
    span.vtPaint=run[0];span.style.cssText=paint(run[0]);span.textContent=run[1];div.appendChild(span);
  }
  return {div,text:trimmed,key,links,soft};
}
function draw(){
  if(!t || writing || !getSelection().isCollapsed || holdSelection)return;
  g.ghostty_render_state_update(t);
  let alternate=!!g.ghostty_terminal_is_alternate_screen(t);
  if(alt!==alternate){
    if(alt)lastTUIPan=scrollX;else lastShellPan=scrollX;
    switched=true;alt=alternate;follows=true;snapshot=[];Phone.alternate(alt);
  }
  let count=alt?0:g.ghostty_terminal_get_scrollback_length(t), from=Math.max(0,count-maxHistory);
  let kept=count-from;
  cursorX=g.ghostty_render_state_get_cursor_x(t);
  cursorY=g.ghostty_render_state_get_cursor_y(t);
  visibleCursor=!!g.ghostty_render_state_get_cursor_visible(t);
  let oldTop=scrollY;
  let anchor=!follows?snapshot[Math.floor(oldTop/rowHeight)]:null;
  if(historyInvalidated || count<lastCount)snapshot=[];
  historyInvalidated=false;
  let dropped=from-Math.max(0,lastCount-maxHistory);
  if(dropped>0 && snapshot.length){
    snapshot.splice(0,dropped);
    historyRows=Math.max(0,historyRows-dropped);
    for(let i=0;i<dropped && main.firstChild;i++)main.firstChild.remove();
  }
  // History is immutable between replays. A streaming frame only reads new
  // history and the active screen, independent of the length of the scrollback.
  const keep=Math.min(historyRows,snapshot.length,kept);
  const next=snapshot.slice(0,keep);
  for(let i=keep;i<kept;i++){
    if(g.ghostty_terminal_get_scrollback_line(t,i+from,ptr,cols)<0)continue;
    const old=readRow(ptr,i+from,true,i);
    old.wrap=old.wrap ?? (i>0 && next[i-1].soft.length===cols);
    next.push(old);
  }
  historyRows=next.length;lastCount=count;
  if(g.ghostty_render_state_get_viewport(t,ptr,cols*rows)!==cols*rows)throw Error();
  for(let j=0;j<rows;j++){
    let line=readRow(ptr+j*cols*16,j,false,next.length);
    line.wrap=!!g.ghostty_terminal_is_row_wrapped(t,j);
    next.push(line)
  }
  // Keep a reader's rows mounted as the viewport advances. Bottom-follow runs only after
  // all new rows are in the document so the jump cannot scroll beyond a painted row.
  for(let i=keep;i<next.length;i++) {
    const existing=main.children[i];
    if(existing===next[i].div)continue;
    if(existing)existing.replaceWith(next[i].div);else main.appendChild(next[i].div)
  }
  while(main.children.length>next.length)main.lastChild.remove();
  snapshot=next;
  placeGrid();
  if(pendingRestore && !alt){
    const saved=pendingRestore;
    follows=false;
    moveVertically(Math.max(0,saved.index+snapshot.length-saved.total)*rowHeight+saved.fraction);
  } else if(follows && !alt)moveBottom();
  else if(anchor && snapshot[Math.floor(oldTop/rowHeight)]!==anchor){
    const at=snapshot.findIndex(a=>a===anchor || a.text===anchor.text);
    if(at>=0)moveVertically(at*rowHeight+(oldTop%rowHeight))
  }
  pendingRestore=null;
  positionNote();
  if(contentChanged){contentChanged=false;Phone.changed()}
  Phone.frame(cursorX,cols);
  g.ghostty_render_state_mark_clean(t);
}
function lines(){return snapshot.map(s=>s.text)}
function searchRows(){
  return snapshot.map((s,i)=>[snapshot[i+1]?.wrap?s.soft:s.text,s.wrap===true]);
}
function match(index,begin,end,lastRow=index){
  if(holdSelection && index<0){mark=null;resetAfterSelection=true;return}
  if(holdSelection || !getSelection().isCollapsed)releaseSelection();
  mark=index<0?null:[index,begin,end,lastRow];
  snapshot=[];
  if(mark)follows=false;
  draw();
  if(mark && main.children[index])main.children[index].scrollIntoView({block:"center",inline:"nearest"});
}
function predict(p){prediction=p;schedule()}
</script></body></html>
""".trimIndent()
