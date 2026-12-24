package dev.cmux.android

/**
 * The WebView equivalent of Ghostty's native paint step. The shipped VT
 * supplies resolved RGB, without its native palette generator or shader.
 * Adapted from Ghostty src/terminal/color.zig, src/renderer/{generic,cell}.zig
 * and src/renderer/shaders/shaders.metal. Copyright (c) 2024 Mitchell Hashimoto,
 * Ghostty contributors. MIT license in the app asset THIRD_PARTY_LICENSES.md.
 */
internal val terminalColorsJS = """
const terminalColors=(()=>{
  // Bits 0…7 belong to Ghostty's cell attributes.
  const cursor=256,search=512,graphic=1024;
  // Keep box drawing, block elements, Powerline, legacy graphics and
  // color emoji out of the foreground contrast adjustment.
  const graphicGlyph=/[\u2500-\u259f\ue0b0-\ue0d7\u{1fb00}-\u{1fbff}\u{1cc00}-\u{1cebf}\ufe0f]|\p{Emoji_Presentation}/u;
  // The viewport and scrollback ABI both lose the original color kind.
  // Explicit RGB equal to a stock slot cannot be distinguished from that slot.
  const stock=[0x1d1f21,0xcc6666,0xb5bd68,0xf0c674,0x81a2be,0xb294bb,0x8abeb7,0xc5c8c6,
    0x666666,0xd54e53,0xb9ca4a,0xe7c547,0x7aa6da,0xc397d8,0x70c0b1,0xeaeaea];
  const levels=[0,95,135,175,215,255];
  for(const r of levels)for(const g of levels)for(const b of levels)stock.push((r<<16)+(g<<8)+b);
  for(let i=0;i<24;i++)stock.push((8+i*10)*0x010101);
  const indices=new Map(stock.map((rgb,index)=>[rgb,index]));
  const hex=code=>"#"+code.toString(16).padStart(6,"0");
  const linear=Array.from({length:256},(_,i)=>{
    const c=i/255;
    return c<=0.04045?c/12.92:Math.pow((c+0.055)/1.055,2.4);
  });
  function channels(rgb){
    const n=parseInt(rgb.slice(1),16);
    return [linear[n>>16],linear[n>>8&255],linear[n&255]];
  }
  // Ghostty interpolates in D65 Lab. CSS lab() has a D50 white point.
  function lab(rgb){
    const [r,g,b]=channels(rgb);
    const f=v=>v>0.008856?Math.cbrt(v):7.787*v+16/116;
    const x=f((r*0.4124564+g*0.3575761+b*0.1804375)/0.95047);
    const y=f(r*0.2126729+g*0.7151522+b*0.0721750);
    const z=f((r*0.0193339+g*0.1191920+b*0.9503041)/1.08883);
    return [116*y-16,500*(x-y),200*(y-z)];
  }
  function srgb([l,a,b]){
    const inv=v=>v*v*v>0.008856?v*v*v:(v-16/116)/7.787;
    const fy=(l+16)/116,x=inv(fy+a/500)*0.95047,y=inv(fy),z=inv(fy-b/200)*1.08883;
    const byte=v=>{
      const c=v>0.0031308?1.055*Math.pow(v,1/2.4)-0.055:12.92*v;
      return Math.round(Math.min(1,Math.max(0,c))*255);
    };
    const red=byte(3.2404542*x-1.5371385*y-0.4985314*z);
    const green=byte(-0.969266*x+1.8760108*y+0.041556*z);
    const blue=byte(0.0556434*x-0.2040259*y+1.0572252*z);
    return hex((red<<16)+(green<<8)+blue);
  }
  function palette(theme){
    const values=stock.map((rgb,i)=>theme["palette-"+i]||hex(rgb));
    if(theme["palette-generate"]!=="true")return values;
    const corners=[theme.background,...values.slice(1,7),theme.foreground].map(lab);
    if(theme["palette-harmonious"]!=="true" && corners[7][0]<corners[0][0])
      [corners[0],corners[7]]=[corners[7],corners[0]];
    const mix=(a,b,t)=>a.map((v,i)=>v+(b[i]-v)*t);
    const put=(i,color)=>{if(!theme["palette-"+i])values[i]=srgb(color)};
    for(let red=0;red<6;red++){
      const edges=[0,2,4,6].map(i=>mix(corners[i],corners[i+1],red/5));
      for(let green=0;green<6;green++){
        const a=mix(edges[0],edges[1],green/5),b=mix(edges[2],edges[3],green/5);
        for(let blue=0;blue<6;blue++)put(16+36*red+6*green+blue,mix(a,b,blue/5));
      }
    }
    for(let i=0;i<24;i++)put(232+i,mix(corners[0],corners[7],(i+1)/25));
    return values;
  }
  function luminance(rgb){
    const [r,g,b]=channels(rgb);
    return r*0.2126+g*0.7152+b*0.0722;
  }
  function contrasted(ink,paper,min){
    const l=luminance(ink)+0.05,p=luminance(paper)+0.05;
    if(Math.max(l,p)/Math.min(l,p)>=min)return ink;
    return 1.05/p>p/0.05?"#ffffff":"#000000";
  }
  function create(theme,foreground,background){
    const colors=palette(theme),bold=theme["bold-color"];
    const min=Number(theme["minimum-contrast"]||1);
    const faint=Math.ceil(Number(theme["faint-opacity"]||0.5)*255).toString(16).padStart(2,"0");
    const cache=new Map();
    function resolve(code,fg,strong){
      if(fg && code===0xcccccc)return strong && bold && bold!=="bright"?bold:foreground;
      if(!fg && !code)return background;
      const index=indices.get(code);
      if(index==null)return hex(code);
      return colors[strong && bold && index<8?index+8:index];
    }
    function paint({fg,bg,flags,key}){
      if(cache.has(key))return cache.get(key);
      let ink=resolve(fg,true,flags&1),paper=resolve(bg,false,false);
      if(flags&16)[ink,paper]=[paper,ink];
      const cellInk=ink,cellPaper=paper;
      const cell=(c,fallback)=>c==="cell-foreground"?cellInk:c==="cell-background"?cellPaper:c||fallback;
      let blend="";
      if(flags&search){
        ink=cell(theme["search-selected-foreground"],"#000000");
        paper=cell(theme["search-selected-background"],"#f2a57e");
      }else if(flags&cursor){
        const block=cell(theme["cursor-color"],foreground);
        ink=cell(theme["cursor-text"],background);
        paper=block;
        const opacity=theme["cursor-opacity"];
        if(opacity)blend=";background:color-mix(in srgb,"+block+" "+opacity+","+background+")";
      }
      if(!(flags&cursor)){
        const adjusted=min>1 && !(flags&graphic)?contrasted(ink,paper,min):ink;
        ink=flags&128 && adjusted===ink?ink+faint:adjusted;
      }
      let css="color:"+ink+";background:"+paper+blend;
      if(theme.background){
        css+=";--vt-selection-foreground:"+cell(theme["selection-foreground"],background)+
          ";--vt-selection-background:"+cell(theme["selection-background"],foreground);
      }
      if(flags&1)css+=";font-weight:bold";
      if(flags&2)css+=";font-style:italic";
      if(flags&4)css+=";text-decoration:underline";
      if(flags&8)css+=";text-decoration:line-through";
      // Bound the style cache even for true-color output with a unique pair per glyph.
      if(cache.size>=2048)cache.clear();
      cache.set(key,css);
      return css;
    }
    return paint;
  }
  return {create,palette,cursor,search,graphic,graphicGlyph};
})();
""".trimIndent()
