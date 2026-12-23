package dev.cmux.android

/** Only these commands can reach the copy cursor. Unrelated keys are consumed locally. */
internal fun terminalCopyKey(stroke: TerminalStroke): String? = when (stroke.key) {
    "left" -> "h"
    "down" -> "j"
    "up" -> "k"
    "right" -> "l"
    "esc" -> "esc"
    "" -> when {
        stroke.mods and (terminalControl or terminalCommand) != 0 -> when (stroke.text.lowercase()) {
            "a" -> "all"
            "c" -> "y"
            else -> null
        }
        else -> stroke.text.takeIf { it.length == 1 && it[0] in "hjklwb0\$gGvy" }
    }
    else -> null
}

/** A DOM Range over the painted Ghostty rows. No terminal text crosses the
 * bridge until the user requests Copy. Offsets follow the DOM's UTF-16 units. */
internal val terminalSelectionJS = """
const terminalSelection=(()=>{
  let anchor=null, head=null, copy=false, visual=false, finger=null, timer=0, raf=0, ignoreTap=false;
  const handles=[];
  let reportedCopy=null;
  function handle(first){
    const element=document.createElement("div");
    element.style.cssText="position:fixed;z-index:1;width:44px;height:44px;display:none;touch-action:none;user-select:none";
    element.id=first?"selection-start":"selection-end";
    const mark=document.createElement("div");
    mark.style.cssText="position:absolute;left:21px;width:2px;background:#168aff;top:14px;bottom:14px";
    const knob=document.createElement("div");
    knob.style.cssText="position:absolute;left:16px;width:12px;height:12px;border-radius:50%;background:#168aff;"+(first?"top:0":"bottom:0");
    element.append(mark,knob);
    document.body.appendChild(element);
    handles.push(element);
    return element;
  }
  const startHandle=handle(true),endHandle=handle(false);
  function line(y){return main.children[y]?.textContent || ""}
  function last(){return Math.max(0,Math.min(main.children.length-1,alt?main.children.length-1:historyRows+cursorY))}
  function clamp(x,n){return Math.max(0,Math.min(x,n))}
  function point(row,col){
    const y=clamp(row,last()),value=line(y);
    let x=clamp(col,value.length-1);
    if(x>0 && /[\uDC00-\uDFFF]/.test(value[x]))x--;
    return {y,x};
  }
  function next(value,x){return x+(value.codePointAt(x)>65535?2:1)}
  function order(a,b){return a.y-b.y || a.x-b.x}
  function ends(){return order(anchor,head)<=0?[anchor,head]:[head,anchor]}
  function edge(p,right){
    const row=main.children[p.y];
    let x=right?next(line(p.y),p.x):p.x;
    for(const span of row.children){
      if(x<=span.textContent.length && span.firstChild)return [span.firstChild,x];
      x-=span.textContent.length;
    }
    return [row,row.childNodes.length];
  }
  function position(el,rect,x){
    if(!rect || !visual){el.style.display="none";return}
    Object.assign(el.style,{display:"block",left:(x-22)+"px",top:(rect.top-14)+"px",height:(rect.height+28)+"px"});
  }
  function layout(){
    if(!holdSelection || !head)return;
    const [a,b]=ends();
    const r=document.createRange();
    r.setStart(...edge(a,false));r.setEnd(...edge(a,true));
    let rect=r.getBoundingClientRect();position(startHandle,rect,rect.left);
    r.setStart(...edge(b,false));r.setEnd(...edge(b,true));
    rect=r.getBoundingClientRect();position(endHandle,rect,rect.right);
  }
  function show(reveal=false){
    const [a,b]=ends(),range=document.createRange();
    range.setStart(...edge(a,false));range.setEnd(...edge(b,true));
    const s=getSelection();
    holdSelection=true;
    s.removeAllRanges();s.addRange(range);
    if(reveal)main.children[head.y].scrollIntoView({block:"nearest",inline:"nearest"});
    layout();
    if(reportedCopy!==copy){reportedCopy=copy;Phone.selection(true,copy)}
  }
  function clear(){
    cancel();
    anchor=head=null;copy=visual=holdSelection=false;
    if(resetAfterSelection){snapshot=[];resetAfterSelection=false}
    for(const h of handles)h.style.display="none";
    getSelection().removeAllRanges();
    reportedCopy=null;
    Phone.selection(false,false);
    schedule();
  }
  function text(){
    if(!holdSelection || !head)return getSelection().toString();
    if(copy && !visual)return line(head.y);
    const [a,b]=ends();
    let out=[];
    for(let i=a.y;i<=b.y;i++){
      const value=line(i);
      const part=value.slice(i===a.y?a.x:0,i===b.y?next(value,b.x):value.length);
      if(i>a.y && !snapshot[i]?.wrap)out.push("\n");
      out.push(part);
    }
    return out.join("");
  }
  function all(){
    if(!main.firstChild)return;
    anchor=point(0,0);head=point(last(),line(last()).length);
    visual=true;show();
  }
  function enter(selectLine=true){
    if(!main.firstChild || alt)return;
    copy=true;visual=selectLine;
    anchor=point(last(),0);
    head=point(last(),selectLine?line(last()).trimEnd().length-1:0);
    show(true);
  }
  function word(p){
    const value=line(p.y);
    const part=x=>/[\p{L}\p{N}_./~:@%+=#?&-]/u.test(String.fromCodePoint(value.codePointAt(x)||32));
    let lo=p.x,hi=p.x;
    if(part(lo)){
      while(lo>0 && part(point(p.y,lo-1).x))lo=point(p.y,lo-1).x;
      while(next(value,hi)<value.length && part(next(value,hi)))hi=next(value,hi);
      while(hi>lo && ".:".includes(value[hi]))hi--;
    }
    anchor=point(p.y,lo);head=point(p.y,hi);
    visual=true;copy=false;show();
  }
  function at(x,y){
    const cx=clamp(x,innerWidth-1),cy=clamp(y,innerHeight-1);
    const r=document.caretRangeFromPoint(cx,cy);
    const node=r?.startContainer, row=node?.parentElement?.parentElement;
    if(node?.nodeType===Node.TEXT_NODE && row?.parentElement===main){
      let offset=r.startOffset;
      for(let part=node.parentElement.previousSibling;part;part=part.previousSibling)offset+=part.textContent.length;
      return point(Array.prototype.indexOf.call(main.children,row),offset);
    }
    const box=main.getBoundingClientRect();
    return point(Math.floor((cy-box.top)/rowHeight),Math.floor((cx-box.left)/(measure.getBoundingClientRect().width/10)));
  }
  function demo(){
    // Use an actual word in the visible build transcript, including on short displays.
    const atY=Math.floor((scrollY+innerHeight*.3)/rowHeight);
    for(let n=0;n<Math.ceil(innerHeight/rowHeight);n++){
      const y=atY+n, row=main.children[y];
      if(!row || row.getBoundingClientRect().bottom>innerHeight)break;
      const match=/\b(?:Checking|Compiling|Finished)\b/.exec(line(y));
      if(match){word(point(y,match.index));return}
    }
    const pos=at(innerWidth*.3,innerHeight*.3);
    for(let y=pos.y;y<=last();y++){
      const x=line(y).search(/[a-zA-Z]/);
      if(x>=0){word(point(y,x));return}
    }
    word(pos);
  }
  function move(key){
    if(!copy || !head)return;
    let {x,y}=head;
    if(key==="v"){visual=!visual;anchor=head}
    if(key==="h")x--;
    if(key==="l")x=next(line(y),x);
    if(key==="k")y--;
    if(key==="j")y++;
    if(key==="0")x=0;
    if(key==="\x24")x=line(y).trimEnd().length-1;
    if(key==="g"||key==="G"){y=key==="g"?0:last();x=0}
    if(key==="w"||key==="b"){
      const forward=key==="w";
      for(let row=y;row>=0 && row<=last() && Math.abs(row-y)<=64;row+=forward?1:-1){
        const starts=Array.from(line(row).matchAll(/[\p{L}\p{N}_]+|[^\p{L}\p{N}_\s]+/gu),m=>m.index);
        const found=forward?starts.find(n=>row>y || n>x):starts.reverse().find(n=>row<y || n<x);
        if(found!=null){y=row;x=found;break}
      }
    }
    head=point(y,x);
    if(!visual)anchor=head;
    show(true);
  }
  function cancel(){
    clearTimeout(timer);cancelAnimationFrame(raf);
    finger=null;timer=raf=0;
  }
  function scroll(now){
    if(!finger?.drag || alt){raf=0;return}
    const zone=Math.min(48,innerHeight/2), y=finger.y;
    const distance=y<zone?y-zone:Math.max(0,y-innerHeight+zone);
    if(!distance){raf=0;return}
    const speed=90+2310*Math.min(1,Math.abs(distance)/zone)**2;
    const old=scrollY, dt=Math.min(50,Math.max(0,now-finger.time));
    finger.time=now;
    window.scrollBy(0,Math.sign(distance)*speed*dt/1000);
    if(old===scrollY && dt>0){raf=0;return}
    extend();
    raf=requestAnimationFrame(scroll);
  }
  function extend(){
    const p=at(finger.x,finger.y),initial=finger.initial;
    if(!initial)head=p;
    else if(order(p,initial.anchor)<0){anchor=initial.head;head=p}
    else if(order(p,initial.head)>0){anchor=initial.anchor;head=p}
    else {anchor=initial.anchor;head=initial.head}
    show();
  }
  function press(){
    if(!finger || finger.drag)return;
    const p=at(finger.x,finger.y), link=pressedLink(p.y,p.x);
    if(link){
      anchor=point(link.anchor.y,link.anchor.x);
      head=point(link.head.y,link.head.x);
      visual=true;copy=false;show();
    }else word(p);
    finger.initial={anchor,head};finger.drag=true;touch=null;
  }
  function begin(e){
    cancel();ignoreTap=false;
    if(e.touches.length!==1 || !main.firstChild)return;
    const p=e.touches[0];
    // A composited WebView can deliver the touch to the underlying row.
    // Prefer the actual target, then the closest visible handle in the hit area.
    const distance=el=>{
      const r=el.getBoundingClientRect();
      if(!r.width || !r.height || p.clientX<r.left || p.clientX>r.right ||
          p.clientY<r.top || p.clientY>r.bottom)return Infinity;
      return Math.hypot(p.clientX-r.left-r.width/2,p.clientY-(el===startHandle?r.top+6:r.bottom-6));
    };
    const h=handles.find(el=>el.contains(e.target)) ||
        (holdSelection && visual && handles.filter(el=>Number.isFinite(distance(el)))
          .sort((a,b)=>distance(a)-distance(b))[0]);
    if(!h && !main.contains(e.target))return;
    finger={x:p.clientX,y:p.clientY,time:performance.now(),start:e.timeStamp,drag:!!h};
    if(h && head){
      const [a,b]=ends();
      anchor=h===startHandle?b:a;
      head=h===startHandle?a:b;
      e.preventDefault();
    }else timer=setTimeout(press,450);
  }
  function drag(e){
    if(!finger)return;
    if(e.touches.length!==1){cancel();return}
    const p=e.touches[0];
    if(!finger.drag && e.timeStamp-finger.start>=450)press();
    if(!finger.drag){
      if(Math.hypot(finger.x-p.clientX,finger.y-p.clientY)>8)cancel();
      return;
    }
    e.preventDefault();
    // Motion samples arriving during an otherwise stationary hold must not
    // shorten the word to the character under the finger.
    if(finger.initial && !finger.moved && Math.hypot(finger.x-p.clientX,finger.y-p.clientY)<=8)return;
    finger.moved=true;
    finger.x=p.clientX;finger.y=p.clientY;
    extend();
    if(!raf){finger.time=performance.now();raf=requestAnimationFrame(scroll)}
  }
  function finish(e){
    if(!finger)return;
    if(!finger.drag && e.timeStamp-finger.start>=450)press();
    if(finger.drag){
      // WebView can coalesce the final motion sample into touchend.
      // A stationary long press still owns the entire original word.
      const p=e.changedTouches?.[0];
      if(p && (!finger.initial || finger.moved || Math.hypot(finger.x-p.clientX,finger.y-p.clientY)>8) &&
          (p.clientX!==finger.x || p.clientY!==finger.y)){
        finger.x=p.clientX;finger.y=p.clientY;
        extend();
      }
      e.preventDefault();ignoreTap=true;
      const [a,b]=ends(),link=selectedLink(a,b);
      if(!copy && link)Phone.link(link,false);
    }else if(holdSelection){
      e.preventDefault();ignoreTap=true;clear();
    }
    cancel();
  }
  function selectedLink(a,b){
    if(b.y-a.y>=12)return null;
    const links=new Set();
    for(let y=a.y;y<=b.y && links.size<2;y++)
      linkAt(y,y===a.y?a.x:0,y===b.y?b.x+1:line(y).length,links);
    return links.size===1?[...links][0]:null;
  }
  function consumeTap(){
    if(ignoreTap){ignoreTap=false;return true}
    if(holdSelection){clear();return true}
    return false;
  }
  document.addEventListener("touchstart",begin,{capture:true,passive:false});
  document.addEventListener("touchmove",drag,{capture:true,passive:false});
  document.addEventListener("touchend",finish,{capture:true,passive:false});
  document.addEventListener("touchcancel",cancel,true);
  main.addEventListener("contextmenu",e=>e.preventDefault());
  window.addEventListener("scroll",layout);
  window.addEventListener("resize",layout);
  return {clear,all,enter,demo,move,consumeTap,text,selectedLink};
})();
""".trimIndent()
