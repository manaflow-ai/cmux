package dev.cmux.android

/**
 * Projection of the existing Ghostty VT WebAssembly ABI bundled by the app.
 * Ghostty owns the terminal state. The document contains no HTML from
 * the shell, cannot navigate or fetch, and has no access to browser storage.
 */
internal val terminalGhosttyPage = """
<!doctype html><html><head><meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none';script-src 'unsafe-inline' 'wasm-unsafe-eval';style-src 'unsafe-inline';base-uri 'none';form-action 'none'">
<meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0">
<style>
* {box-sizing:border-box}
html {background:#000;color:#e6e6e6;overflow-anchor:none}
body {margin:0;padding:4px 6px;font:12px/16px monospace;
      font-variant-ligatures:none;letter-spacing:0;overflow-anchor:none}
#rows{width:max-content;min-width:100%;white-space:pre}
#rows>div {height:var(--row);line-height:var(--row)}
#measure {position:absolute;visibility:hidden;top:0;left:0}
::selection {background:#025ac8;color:white}
mark {background:#ffe065;color:#171717}
</style></head><body><span id="measure">0000000000</span><main id="rows" role="log" aria-label="Terminal output"></main>
<script>
"use strict";
let binary, g, t, ptr, scratch, chars, cols, rows, rowHeight, viewCols, viewRows;
let alt=false, follows=true, visibleCursor=false, cursorX=0, cursorY=0, lastCount=0;
let main=document.getElementById("rows"), measure=document.getElementById("measure");
let light=false, prediction=null, dirty=false, historyRows=0, pendingRestore=null;
let holdSelection=false, resetAfterSelection=false, snapshot=[], mark=null, previousTop=0, touch=null, selectionTimer=0, pinch=null;
const inputLimit=65536, maxHistory=10000;
let contentChanged=false, hyperlinks;
function encode(bytes) {
  let s="";
  for(let i=0;i<bytes.length;i+=4096) s+=String.fromCharCode(...bytes.subarray(i,i+4096));
  return btoa(s);
}
function decode(data) {return Uint8Array.from(atob(data), c=>c.charCodeAt(0))}
function input(bytes) {if(bytes.length) Phone.keys(encode(bytes))}
let canvasBackground="#000";
function init(wasm,size,isLight,family,background) {
  try {
    binary=new WebAssembly.Module(decode(wasm));
    light=isLight;
    canvasBackground=background || (light?"#fff":"#000");
    document.documentElement.style.background=canvasBackground;
    if(light)document.documentElement.style.color="#18181a";
    document.body.style.fontFamily=family+",monospace";
    document.body.style.fontSize=size+"px";
    rowHeight=Math.ceil(size*1.31);
    document.body.style.setProperty("--row",rowHeight+"px");
    document.body.style.lineHeight=rowHeight+"px";
    new ResizeObserver(resize).observe(document.documentElement);
    window.addEventListener("resize",resize);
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
function resize(){
  let width=measure.getBoundingClientRect().width/10;
  if(width<=0 || innerHeight<20 || innerWidth<25) return;
  let c=Math.max(2,Math.floor((innerWidth-12)/width)), r=Math.max(2,Math.floor((innerHeight-8)/rowHeight));
  if(viewCols===c && viewRows===r) return;
  viewCols=c; viewRows=r;
  if(!t) reset(c,r);
  Phone.size(c,r);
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
    if(replay){
      if(holdSelection || !getSelection().isCollapsed)releaseSelection();
      reset(c,r,preserveModes);
    }
    const bytes=decode(data);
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
function moveBottom() {
  follows=true; window.scrollTo(scrollX,document.documentElement.scrollHeight); Phone.scrolled(false);
}
function nearBottom(){
  return document.documentElement.scrollHeight-innerHeight-scrollY<Math.max(2,rowHeight*0.7)
}
window.addEventListener("scroll",()=>{
  if(!t)return;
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
// Resolve the selected point inside a logical line, including soft wraps, without
// putting links or terminal-controlled markup in the WebView document.
function linkAt(row,col,until=col+1,seen=null){
  if(!snapshot[row])return null;
  let left=row, right=row;
  while(left>0 && row-left<32 && snapshot[left].wrap)left--;
  while(right+1<snapshot.length && right-row<32 && snapshot[right+1].wrap)right++;
  let line="",at=col,linked=[];
  for(let i=left;i<=right;i++){
    if(i<row)at+=snapshot[i].text.length;
    for(const span of snapshot[i].links){
      const start=line.length+span[0], end=line.length+span[1];
      const last=linked[linked.length-1];
      if(last && last[1]===start)last[1]=end;else linked.push([start,end]);
    }
    line+=snapshot[i].text;
  }
  const overlaps=(start,end)=>at<end && at+until-col>start;
  for(const [start,end] of linked){
    if(!overlaps(start,end))continue;
    const target=hyperlinks.destination(line.slice(start,end));
    if(!seen)return target;
    if(target)seen.add(target);
  }
  let matches=/(?:https?:\/\/|file:\/\/|localhost:|127\.0\.0\.1:|0\.0\.0\.0:|\[::1\]:|(?:^|(?<=\s))\/)[^\s<>"']+/gi;
  for(let m; (m=matches.exec(line));){
    let target=m[0].replace(/[.,;:!?)\]]+$/,"");
    if(target.startsWith("/") || target.startsWith("file:"))target=target.replace(/:\d+(?::\d+)?$/,"");
    if(!overlaps(m.index,m.index+target.length) || target.length>8192)continue;
    if(!seen)return target;
    if(!linked.some(([a,b])=>m.index<b && m.index+target.length>a))seen.add(target);
  }
  return null;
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
function color(code,fg) {
  if(code===0xcccccc && fg)return light?"#18181a":"#e6e6e6";
  if(!fg && !code)return canvasBackground;
  return "#"+code.toString(16).padStart(6,"0");
}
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
  let runs=[],text="",last="",lastText="",links=[],printed=0;
  let cursor=!old && visibleCursor && y===cursorY;
  for(let x=0;x<cols;x++){
    const o=x*16;
    if(!view[o+11])continue;
    let value=glyph(view,o,y,x,old);
    let fg=view[o+4]*65536+view[o+5]*256+view[o+6];
    let bg=view[o+7]*65536+view[o+8]*256+view[o+9];
    let attr=view[o+10], invert=!!(attr&16);
    if(cursor && prediction) {
      const p=prediction.glyphs.find(a=>x===cursorX+a[0]);
      if(p) {value=p[2]===2?" ":String.fromCodePoint(p[1]);if(p[2]===0)attr|=4}
    }
    if(cursor && x===cursorX+(prediction?prediction.caret:0))invert=!invert;
    if(attr&32)value=" ";
    let foreground=color(fg,true),background=color(bg,false);
    let style="color:"+(invert?background:foreground)+";background:"+(invert?foreground:background);
    if(attr&1)style+=";font-weight:bold";
    if(attr&2)style+=";font-style:italic";
    if(attr&4)style+=";text-decoration:underline";
    if(attr&8)style+=";text-decoration:line-through";
    if(attr&128)style+=";opacity:0.6";
    if(view[o+12]){
      const prev=links[links.length-1],end=text.length+value.length;
      if(prev && prev[1]===text.length)prev[1]=end;else links.push([text.length,end]);
    }
    if(mark && index>=mark[0] && index<=mark[3] &&
      (index!==mark[0] || text.length+value.length>mark[1]) &&
      (index!==mark[3] || text.length<mark[2]))style="color:#111;background:#ffe065";
    if(style!==last){if(lastText)runs.push([last,lastText]);last=style;lastText=""}
    lastText+=value;text+=value;
    if(view[o] || view[o+1] || view[o+2] || view[o+3])printed=text.length;
  }
  if(lastText)runs.push([last,lastText]);
  const key=runs.map(r=>r[0]+":"+r[1].length).join("|")+"/"+links.join(":");
  const current=snapshot[index];
  const trimmed=text.slice(0,Math.max(text.trimEnd().length,links.length?links[links.length-1][1]:0));
  const soft=text.slice(0,Math.max(trimmed.length,printed));
  if(current && current.text===trimmed && current.soft===soft && current.key===key)return current;
  const div=document.createElement("div");
  for(let run of runs){
    const span=document.createElement("span");
    span.style.cssText=run[0];span.textContent=run[1];div.appendChild(span);
  }
  return {div,text:trimmed,key,links,soft};
}
function draw(){
  if(!t || !getSelection().isCollapsed || holdSelection)return;
  g.ghostty_render_state_update(t);
  let alternate=!!g.ghostty_terminal_is_alternate_screen(t);
  if(alt!==alternate){alt=alternate;follows=true;snapshot=[];Phone.alternate(alt)}
  let count=alt?0:g.ghostty_terminal_get_scrollback_length(t), from=Math.max(0,count-maxHistory);
  let kept=count-from;
  cursorX=g.ghostty_render_state_get_cursor_x(t);
  cursorY=g.ghostty_render_state_get_cursor_y(t);
  visibleCursor=!!g.ghostty_render_state_get_cursor_visible(t);
  let oldTop=scrollY;
  let anchor=!follows?snapshot[Math.floor(oldTop/rowHeight)]:null;
  if(count<lastCount)snapshot=[];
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
  if(pendingRestore && !alt){
    const saved=pendingRestore;
    follows=false;
    window.scrollTo(scrollX,Math.max(0,saved.index+snapshot.length-saved.total)*rowHeight+saved.fraction);
  } else if(follows)moveBottom();
  else if(anchor && snapshot[Math.floor(oldTop/rowHeight)]!==anchor){
    const at=snapshot.findIndex(a=>a===anchor || a.text===anchor.text);
    if(at>=0)window.scrollTo(scrollX,at*rowHeight+(oldTop%rowHeight))
  }
  pendingRestore=null;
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
