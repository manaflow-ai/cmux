var Y=globalThis.__paneChunks["chunks/chunk-MSA2FCKA.js"],Re=Y.a,V=Y.b;var f=globalThis.__paneChunks["chunks/chunk-6EGHUK5C.js"],G=f.a,D=f.b,L=f.c,B=f.d,N=f.e,y=f.f,H=f.g,O=f.h,W=f.i,q=f.j;var k=globalThis.__paneChunks["chunks/chunk-FJUYPUCI.js"],ye=k.a,Le=k.b,ke=k.c,j=k.d;var b=globalThis.__paneChunks["chunks/chunk-AGUTHYXR.js"],Me=b.a,Ce=b.b,Fe=b.c,Ue=b.d,Pe=b.e,ze=b.f,De=b.g,Be=b.h;var ce=globalThis.__paneChunks["chunks/chunk-6C6LXWC3.js"],Oe=ce.a;var K=globalThis.__paneChunks["chunks/chunk-ESKCFI6F.js"],R=K.a,Ie=K.b;var S=globalThis.__paneChunks["chunks/chunk-ORJLERH4.js"],Ye=S.a,Ve=S.b,Ge=S.c,He=S.d;R();R();function E(e,t,i){if(i==="webgl2")return`#version 300 es
precision highp float;
`+e.replaceAll("ATTR ","in ").replaceAll("VARY ",t==="vertex"?"out ":"in ").replace("OUT_DECL","out vec4 cmuxColor;").replaceAll("OUT_COLOR","cmuxColor").replaceAll("SAMPLE(","textureLod(");let r=i==="webgl1-lod"&&t==="fragment";return(r?`#extension GL_EXT_shader_texture_lod : enable
`:"")+`precision highp float;
`+e.replaceAll("ATTR ","attribute ").replaceAll("VARY ","varying ").replace("OUT_DECL","").replaceAll("OUT_COLOR","gl_FragColor").replaceAll("SAMPLE(",r?"texture2DLodEXT(":"texture2D(")}R();R();var ae=`
uniform sampler2D u_tex;
uniform vec4 u_art;
uniform vec2 u_texSize;
uniform vec4 u_tint;
uniform vec4 u_surface;
uniform vec3 u_veil;
uniform vec3 u_ink;
uniform float u_adapt;
uniform float u_pass;
uniform float u_margin;
uniform float u_dpr;
uniform float u_ior;
uniform vec3 u_pointer;
VARY vec2 v_p;
VARY vec4 v_rect;
VARY vec4 v_clip;
VARY vec4 v_shape;
VARY vec4 v_extra;
OUT_DECL

float sdRound(vec2 p, vec2 b, float r) {
  vec2 q = abs(p) - (b - r);
  return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

vec3 tap(vec2 p, float lod) {
  vec2 uv = clamp((p - u_art.xy) / u_art.zw, vec2(0.0), vec2(1.0));
  return SAMPLE(u_tex, uv, lod).rgb;
}

// The mip level whose footprint reads like a gaussian of sigma CSS px over the prefiltered still.
float lodFor(float sigma) {
  float texels = sigma * u_texSize.x / u_art.z;
  return texels < 0.6 ? 0.0 : log2(texels * 2.5);
}

float luma(vec3 c) { return dot(c, vec3(0.2126, 0.7152, 0.0722)); }

void main() {
  vec2 halfSize = v_rect.zw * 0.5;
  vec2 center = v_rect.xy + halfSize;
  vec2 lp = v_p - center;
  float minHalf = min(halfSize.x, halfSize.y);
  float r = min(v_shape.x, minHalf);
  float sd = sdRound(lp, halfSize, r);
  bool inClip = v_p.x >= v_clip.x && v_p.y >= v_clip.y && v_p.x < v_clip.z && v_p.y < v_clip.w;
  if (u_pass < 0.5) {
    // The copy around the glass, fading out: what is already under the page (one texel).
    if (inClip && sd < 0.0) discard;
    float fade = 1.0 - smoothstep(0.0, u_margin, max(sd, 0.0));
    if (fade <= 0.0) discard;
    vec3 around = mix(tap(v_p, 0.0), u_tint.rgb, u_tint.a);
    around = mix(around, u_surface.rgb, u_surface.a);
    OUT_COLOR = vec4(around * fade, fade);
    return;
  }
  if (!inClip || sd >= 0.0) discard;
  float alpha = clamp(-sd * u_dpr, 0.0, 1.0) * v_extra.x;
  float energy = v_extra.w;
  // The slab: refraction (CSS px) is its thickness; the rim band is where its height rises.
  float thickness = v_shape.y * (1.0 + 0.25 * energy);
  float band = min(minHalf, max(thickness * 2.6, 10.0));
  float t = clamp(-sd / band, 0.0, 1.0);
  // Convex superellipse height h = (1 - (1 - t)^3)^(1/3), and its slope dh/dt: steep at the rim,
  // flat a third of the band in, so the bend is a rim, not a bowl.
  float k = 1.0 - t;
  float k3 = k * k * k;
  float h = pow(max(1.0 - k3, 1e-4), 1.0 / 3.0);
  float slope = k * k * pow(max(1.0 - k3, 1e-3), -2.0 / 3.0);
  // The outward edge normal of the same box with a corner no smaller than the band (no seam).
  float rn = min(max(r, band), minHalf);
  vec2 q = abs(lp) - (halfSize - rn);
  vec2 n = (q.x > 0.0 && q.y > 0.0) ? normalize(q) : (q.x > q.y ? vec2(1.0, 0.0) : vec2(0.0, 1.0));
  n *= vec2(lp.x < 0.0 ? -1.0 : 1.0, lp.y < 0.0 ? -1.0 : 1.0);
  // The surface normal: the height falls toward the rim, so it tips outward by the slope.
  vec3 N = normalize(vec3(n * min(slope * 1.2, 6.0), 1.0));
  // Snell: the eye ray (straight in) bends at the surface and crosses the slab to the back face.
  vec3 R = refract(vec3(0.0, 0.0, -1.0), N, 1.0 / u_ior);
  // The ray crosses more glass at the rim than in the middle; at the very rim it shifts about
  // the thickness, a third of the band in about a fifth of it.
  float depth = thickness * (1.3 - 0.7 * h);
  vec2 shift = R.xy / max(-R.z, 0.2) * depth;
  // Lensing: the middle reads the wallpaper a little closer, as a thick lens does.
  vec2 base = v_p - lp * (v_extra.z + 0.02 * energy);
  float sigma = v_shape.z;
  float lod = lodFor(sigma);
  vec2 at = base + shift;
  vec3 color;
  float d = v_shape.w;
  if (d > 0.0 && t < 1.0) {
    // Dispersion on the rim only: each channel refracts by its own index.
    color = vec3(tap(base + shift * (1.0 - d), lod).r, tap(at, lod).g, tap(base + shift * (1.0 + d), lod).b);
  } else {
    color = tap(at, lod);
  }
  color = mix(color, u_tint.rgb, u_tint.a);
  color = mix(color, u_surface.rgb, u_surface.a);
  // Adaptive veil: the backdrop under this glass against the text color; where they are close, the
  // theme's surface comes up under the text, else it stays clear. The worst of five coarse texels
  // (the middle and each quadrant's middle), not one average of the whole glass: the glass lab
  // (2026-11-19, b8cadc3c) found a dark average leaving the veil at 4% over bright swirls that set
  // the worst text pixel (selected rows 3.90:1 over a bright painting, 4.02:1 over a dark one).
  vec2 lodSpan = v_rect.zw * u_texSize / u_art.zw;
  float quarterLod = log2(max(max(lodSpan.x, lodSpan.y) * 0.5, 1.0)) - 1.0;
  float inkLuma = luma(u_ink);
  float gap = abs(luma(mix(tap(center, quarterLod + 1.0), u_tint.rgb, u_tint.a)) - inkLuma);
  vec2 quad = halfSize * 0.5;
  gap = min(gap, abs(luma(mix(tap(center + vec2(-quad.x, -quad.y), quarterLod), u_tint.rgb, u_tint.a)) - inkLuma));
  gap = min(gap, abs(luma(mix(tap(center + vec2(quad.x, -quad.y), quarterLod), u_tint.rgb, u_tint.a)) - inkLuma));
  gap = min(gap, abs(luma(mix(tap(center + vec2(-quad.x, quad.y), quarterLod), u_tint.rgb, u_tint.a)) - inkLuma));
  gap = min(gap, abs(luma(mix(tap(center + vec2(quad.x, quad.y), quarterLod), u_tint.rgb, u_tint.a)) - inkLuma));
  float veil = u_adapt * clamp((0.62 - gap) / 0.42, 0.0, 1.0);
  color = mix(color, u_veil, veil);
  // Light: a key light (above, a little left, swung toward the pointer when it is near this glass)
  // and a fainter fill from the far side, on a band at the rim; a Fresnel sheen where the slab tilts.
  float gloss = v_extra.y;
  if (gloss > 0.0) {
    vec2 key = normalize(vec2(-0.42, -1.0));
    vec2 toPointer = u_pointer.xy - center;
    float near = u_pointer.z * (1.0 - smoothstep(minHalf, minHalf + 420.0, length(toPointer)));
    if (near > 0.0 && dot(toPointer, toPointer) > 1.0) key = normalize(mix(key, normalize(toPointer), near));
    float facing = dot(n, key);
    float rimWidth = max(1.5, min(band * 0.32, 6.0));
    float rim = 1.0 - smoothstep(0.0, rimWidth, -sd);
    float fresnel = pow(1.0 - N.z, 2.0);
    float light = pow(max(facing, 0.0), 1.6) + 0.35 * pow(max(-facing, 0.0), 2.5);
    float lit = (rim * light * 0.7 + fresnel * (0.18 + 0.22 * max(facing, 0.0))) * gloss * (1.0 + 0.6 * energy);
    color += vec3(lit);
    // The far side of the rim shades a little, so the rim reads on a bright backdrop too.
    color *= 1.0 - rim * 0.12 * max(-facing, 0.0) * gloss;
  }
  OUT_COLOR = vec4(min(color, vec3(1.0)) * alpha, alpha);
}`,se=`
ATTR vec2 a_pos;
VARY vec2 v_uv;
void main() {
  v_uv = a_pos;
  gl_Position = vec4(a_pos * 2.0 - 1.0, 0.0, 1.0);
}`,ne=`
uniform sampler2D u_src;
uniform vec2 u_step;
uniform float u_lod;
VARY vec2 v_uv;
OUT_DECL
void main() {
  vec3 sum = SAMPLE(u_src, v_uv, u_lod).rgb * 0.2270;
  sum += (SAMPLE(u_src, v_uv + u_step, u_lod).rgb + SAMPLE(u_src, v_uv - u_step, u_lod).rgb) * 0.1945;
  sum += (SAMPLE(u_src, v_uv + 2.0 * u_step, u_lod).rgb + SAMPLE(u_src, v_uv - 2.0 * u_step, u_lod).rgb) * 0.1216;
  sum += (SAMPLE(u_src, v_uv + 3.0 * u_step, u_lod).rgb + SAMPLE(u_src, v_uv - 3.0 * u_step, u_lod).rgb) * 0.0541;
  OUT_COLOR = vec4(sum / 0.9674, 1.0);
}`,Q="data-glass-engine",J="data-glass-engine-draws",de=["u_veil","u_ink","u_adapt","u_ior","u_pointer"],pe=1.5,fe=.6,me=class oe{constructor(t,i,r,a){this.gl=t,this.explicitLod=a,this.program=i,this.quad=r,this.step=t.getUniformLocation(i,"u_step"),this.lod=t.getUniformLocation(i,"u_lod"),t.useProgram(i),t.uniform1i(t.getUniformLocation(i,"u_src"),0)}gl;explicitLod;program;quad;step;lod;targets=null;runs=0;static create(t,i){let r=$(t,t.VERTEX_SHADER,E(se,"vertex",i)),a=$(t,t.FRAGMENT_SHADER,E(ne,"fragment",i)),s=t.createProgram(),o=t.createBuffer();return!r||!a||!s||!o||(t.attachShader(s,r),t.attachShader(s,a),t.bindAttribLocation(s,0,"a_pos"),t.linkProgram(s),!t.getProgramParameter(s,t.LINK_STATUS))?null:(t.bindBuffer(t.ARRAY_BUFFER,o),t.bufferData(t.ARRAY_BUFFER,new Float32Array([0,0,1,0,0,1,0,1,1,0,1,1]),t.STATIC_DRAW),new oe(t,s,o,i!=="webgl1"))}run(t,i,r,a){if(a<.6)return{texture:t,size:[i,r]};let s=this.gl,o=Math.max(0,Math.floor(Math.log2(a/2))),n=Math.max(1,i>>o),l=Math.max(1,r>>o),h=a/2**o,u=this.targetsFor(n,l);if(!u)return{texture:t,size:[i,r]};this.runs++,s.useProgram(this.program),s.bindBuffer(s.ARRAY_BUFFER,this.quad);for(let p=1;p<5;p++)s.disableVertexAttribArray(p);s.enableVertexAttribArray(0),s.vertexAttribPointer(0,2,s.FLOAT,!1,8,0),s.disable(s.BLEND),s.viewport(0,0,n,l),s.activeTexture(s.TEXTURE0);let m=h/2.4,v=[[t,u[0],m/n,0,this.explicitLod?o:0],[u[0].texture,u[1],0,m/l,0]];for(let[p,A,U,P,c]of v)s.bindFramebuffer(s.FRAMEBUFFER,A.framebuffer),s.bindTexture(s.TEXTURE_2D,p),s.uniform2f(this.step,U,P),s.uniform1f(this.lod,c),s.drawArrays(s.TRIANGLES,0,6);return s.bindFramebuffer(s.FRAMEBUFFER,null),s.bindTexture(s.TEXTURE_2D,u[1].texture),s.texParameteri(s.TEXTURE_2D,s.TEXTURE_MIN_FILTER,s.LINEAR_MIPMAP_LINEAR),s.generateMipmap(s.TEXTURE_2D),s.enable(s.BLEND),{texture:u[1].texture,size:[n,l]}}targetsFor(t,i){let r=this.targets;if(r&&r[0].width===t&&r[0].height===i)return r;this.release();let a=Z(this.gl,t,i),s=Z(this.gl,t,i);return!a||!s?null:(this.targets=[a,s],this.targets)}release(){for(let t of this.targets??[])this.gl.deleteFramebuffer(t.framebuffer),this.gl.deleteTexture(t.texture);this.targets=null}};function Z(e,t,i){let r=e.createTexture(),a=e.createFramebuffer();if(!r||!a)return null;e.bindTexture(e.TEXTURE_2D,r),e.texImage2D(e.TEXTURE_2D,0,e.RGBA,t,i,0,e.RGBA,e.UNSIGNED_BYTE,null),e.texParameteri(e.TEXTURE_2D,e.TEXTURE_MIN_FILTER,e.LINEAR),e.texParameteri(e.TEXTURE_2D,e.TEXTURE_MAG_FILTER,e.LINEAR),e.texParameteri(e.TEXTURE_2D,e.TEXTURE_WRAP_S,e.CLAMP_TO_EDGE),e.texParameteri(e.TEXTURE_2D,e.TEXTURE_WRAP_T,e.CLAMP_TO_EDGE),e.bindFramebuffer(e.FRAMEBUFFER,a),e.framebufferTexture2D(e.FRAMEBUFFER,e.COLOR_ATTACHMENT0,e.TEXTURE_2D,r,0);let s=e.checkFramebufferStatus(e.FRAMEBUFFER)===e.FRAMEBUFFER_COMPLETE;return e.bindFramebuffer(e.FRAMEBUFFER,null),s?{framebuffer:a,texture:r,width:t,height:i}:(e.deleteFramebuffer(a),e.deleteTexture(r),null)}function $(e,t,i){let r=e.createShader(t);return r?(e.shaderSource(r,i),e.compileShader(r),!e.getShaderParameter(r,e.COMPILE_STATUS)&&!e.isContextLost()?(console.warn("cmux glass engine: shader",e.getShaderInfoLog(r)),null):r):null}var I=.28,ee=.5,ge=class{constructor(e){this.onMove=e}onMove;value=[0,0,0];target=[0,0,0];doc=null;attach(e){this.doc||(this.doc=e,e.addEventListener("pointermove",this.onPointer,{passive:!0}),e.documentElement.addEventListener("pointerleave",this.onLeave,{passive:!0}))}detach(){this.doc?.removeEventListener("pointermove",this.onPointer),this.doc?.documentElement.removeEventListener("pointerleave",this.onLeave),this.doc=null,this.value[2]=0,this.target[2]=0}step(){let e=this.value,t=this.target,i=t[0]-e[0],r=t[1]-e[1],a=t[2]-e[2];return Math.abs(i)<ee&&Math.abs(r)<ee&&Math.abs(a)<.01?(e[0]=t[0],e[1]=t[1],e[2]=t[2],!1):(e[0]+=i*I,e[1]+=r*I,e[2]+=a*I,!0)}onPointer=e=>{this.target[2]===0&&(this.value[0]=e.clientX,this.value[1]=e.clientY),this.target=[e.clientX,e.clientY,1],this.onMove()};onLeave=()=>{this.target[2]=0,this.onMove()}};function _e(e,t){let i=e.getAttribute("data-cmux-motion");return i==="off"||i==="reduced"?!0:typeof t.matchMedia=="function"&&t.matchMedia("(prefers-reduced-motion: reduce)").matches}function ve(e,t){return Math.max(e*.85,Math.min(1,t/40))}R();var be={id:"glass-engine",title:"Glass engine",description:"The lens's glass as a refracting slab: Snell refraction through a superellipse rim, a key light that follows the pointer, a Fresnel sheen, a veil that rises only where the wallpaper fights the text, and a flex when the glass moves. Compare the rim, the light and the text over the busy part of the wallpaper.",arms:{off:{label:"Lens",description:"The lens as it ships: quarter-circle bend, fixed rim light, fixed tint."},on:{label:"Engine",description:"The glass engine over the same still."}},defaultArm:"off"},C=32,_=48,te=240,xe=20,w=18,T=6,M=1024,Ee="(prefers-reduced-transparency: reduce)",le=`
ATTR vec2 a_pos;
ATTR vec4 a_rect;
ATTR vec4 a_clip;
ATTR vec4 a_shape;
ATTR vec4 a_extra;
uniform vec2 u_view;
VARY vec2 v_p;
VARY vec4 v_rect;
VARY vec4 v_clip;
VARY vec4 v_shape;
VARY vec4 v_extra;
void main() {
  v_p = a_pos;
  v_rect = a_rect;
  v_clip = a_clip;
  v_shape = a_shape;
  v_extra = a_extra;
  vec2 ndc = a_pos / u_view * 2.0 - 1.0;
  gl_Position = vec4(ndc.x, -ndc.y, 0.0, 1.0);
}`,he=`
uniform sampler2D u_tex;
uniform vec4 u_art;
uniform vec2 u_texSize;
uniform float u_artBlur;
uniform vec4 u_tint;
uniform vec4 u_surface;
uniform float u_pass;
uniform float u_margin;
uniform float u_dpr;
VARY vec2 v_p;
VARY vec4 v_rect;
VARY vec4 v_clip;
VARY vec4 v_shape;
VARY vec4 v_extra;
OUT_DECL

float sdRound(vec2 p, vec2 b, float r) {
  vec2 q = abs(p) - (b - r);
  return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

vec3 tap(vec2 p, float lod) {
  vec2 uv = clamp((p - u_art.xy) / u_art.zw, vec2(0.0), vec2(1.0));
  return SAMPLE(u_tex, uv, lod).rgb;
}

// A gaussian-like blur of sigma CSS px: the mip level about a quarter of sigma, then a center and
// two rings of taps, so it reads smooth with no blocky mips.
vec3 frosted(vec2 p, float sigma) {
  float texels = sigma * u_texSize.x / u_art.z;
  if (texels < 0.6) return tap(p, 0.0);
  float lod = max(0.0, log2(texels) - 1.5);
  vec3 sum = tap(p, lod) * 0.16;
  float a = sigma * 0.7;
  float b = sigma * 1.6;
  sum += (tap(p + vec2(a, 0.0), lod) + tap(p - vec2(a, 0.0), lod) + tap(p + vec2(0.0, a), lod) + tap(p - vec2(0.0, a), lod)) * 0.13;
  vec2 d = vec2(b, b) * 0.7071;
  sum += (tap(p + d, lod) + tap(p - d, lod) + tap(p + vec2(d.x, -d.y), lod) + tap(p - vec2(d.x, -d.y), lod)) * 0.08;
  return sum;
}

void main() {
  vec2 halfSize = v_rect.zw * 0.5;
  vec2 lp = v_p - (v_rect.xy + halfSize);
  float minHalf = min(halfSize.x, halfSize.y);
  float r = min(v_shape.x, minHalf);
  float sd = sdRound(lp, halfSize, r);
  bool inClip = v_p.x >= v_clip.x && v_p.y >= v_clip.y && v_p.x < v_clip.z && v_p.y < v_clip.w;
  vec3 color;
  float alpha;
  if (u_pass < 0.5) {
    // The copy around the glass, fading out: what is already under the page.
    if (inClip && sd < 0.0) discard;
    alpha = 1.0 - smoothstep(0.0, u_margin, max(sd, 0.0));
    if (alpha <= 0.0) discard;
    color = frosted(v_p, u_artBlur);
  } else {
    if (!inClip || sd >= 0.0) discard;
    alpha = clamp(-sd * u_dpr, 0.0, 1.0) * v_extra.x;
    float refraction = v_shape.y;
    float band = min(minHalf, max(refraction * 3.0, 8.0));
    float t = clamp(-sd / band, 0.0, 1.0);
    float bend = refraction * (1.0 - sqrt(max(0.0, t * (2.0 - t))));
    // The edge normal of the same box with a corner no smaller than the band: smooth everywhere
    // the bend reaches, with no seam along the diagonals.
    float rn = min(max(r, band), minHalf);
    vec2 q = abs(lp) - (halfSize - rn);
    vec2 n = (q.x > 0.0 && q.y > 0.0) ? normalize(q) : (q.x > q.y ? vec2(1.0, 0.0) : vec2(0.0, 1.0));
    n *= vec2(lp.x < 0.0 ? -1.0 : 1.0, lp.y < 0.0 ? -1.0 : 1.0);
    float sigma = sqrt(u_artBlur * u_artBlur + v_shape.z * v_shape.z);
    float d = v_shape.w;
    // Magnify: the center reads the wallpaper a little closer, as a thick lens does.
    vec2 base = v_p - lp * v_extra.z;
    vec2 at = base - n * bend;
    if (d > 0.0) {
      color = vec3(
        frosted(at, sigma).r,
        frosted(base - n * bend * (1.0 + d), sigma).g,
        frosted(base - n * bend * (1.0 + 2.0 * d), sigma).b);
    } else {
      color = frosted(at, sigma);
    }
    color = mix(color, u_tint.rgb, u_tint.a);
    color = mix(color, u_surface.rgb, u_surface.a);
    // Gloss: the rim facing the light (above, a little left) catches a bright line that thins
    // away round the corners, the opposite rim a fainter one, as light through a thick edge.
    // No texture taps: a few ALU ops per rim pixel.
    float gloss = v_extra.y;
    if (gloss > 0.0) {
      float facing = dot(n, normalize(vec2(-0.42, -1.0)));
      float rim = 1.0 - smoothstep(0.0, max(1.5, min(band * 0.4, 7.0)), -sd);
      float light = pow(max(facing, 0.0), 2.0) + 0.4 * pow(max(-facing, 0.0), 3.0);
      color += vec3(rim * light * gloss * 0.6);
    }
    OUT_COLOR = vec4(min(color, vec3(1.0)) * alpha, alpha);
    return;
  }
  color = mix(color, u_tint.rgb, u_tint.a);
  color = mix(color, u_surface.rgb, u_surface.a);
  OUT_COLOR = vec4(color * alpha, alpha);
}`;function tt(e,t="lens"){if(t==="prefilter")return{vertex:E(se,"vertex",e),fragment:E(ne,"fragment",e)};let i=t==="engine"?ae:he;return{vertex:E(le,"vertex",e),fragment:E(i,"fragment",e)}}function ie(e,t,i){let r=e.createShader(t);return r?(e.shaderSource(r,i),e.compileShader(r),!e.getShaderParameter(r,e.COMPILE_STATUS)&&!e.isContextLost()?(console.warn("cmux glass lens: shader",e.getShaderInfoLog(r)),null):r):null}function X(e,t){let i={alpha:!0,premultipliedAlpha:!0,antialias:!1,depth:!1,stencil:!1,preserveDrawingBuffer:!1,powerPreference:"low-power"},r=e.getContext("webgl2",i),a=r??e.getContext("webgl",i);if(!a)return null;let s=r?"webgl2":a.getExtension("EXT_shader_texture_lod")?"webgl1-lod":"webgl1",o=ie(a,a.VERTEX_SHADER,E(le,"vertex",s)),n=ie(a,a.FRAGMENT_SHADER,E(t?ae:he,"fragment",s)),l=a.createProgram();if(!o||!n||!l)return null;if(a.attachShader(l,o),a.attachShader(l,n),["a_pos","a_rect","a_clip","a_shape","a_extra"].forEach((p,A)=>a.bindAttribLocation(l,A,p)),a.linkProgram(l),!a.getProgramParameter(l,a.LINK_STATUS))return console.warn("cmux glass lens: link",a.getProgramInfoLog(l)),null;let h=a.createBuffer(),u=a.createTexture();if(!h||!u)return null;let m=t?me.create(a,s):null;if(t&&!m)return X(e,!1);a.bindBuffer(a.ARRAY_BUFFER,h),a.bufferData(a.ARRAY_BUFFER,C*T*w*4,a.DYNAMIC_DRAW),ue(a,l,h);let v={};for(let p of["u_view","u_tex","u_art","u_texSize","u_artBlur","u_tint","u_surface","u_pass","u_margin","u_dpr",...de])v[p]=a.getUniformLocation(l,p);return a.uniform1i(v.u_tex,0),a.uniform1f(v.u_margin,_),a.enable(a.BLEND),a.blendFunc(a.ONE,a.ONE_MINUS_SRC_ALPHA),a.activeTexture(a.TEXTURE0),a.bindTexture(a.TEXTURE_2D,u),{gl:a,program:l,buffer:h,texture:u,uniforms:v,engine:t,prefilter:m,sampled:u}}function ue(e,t,i){e.useProgram(t),e.bindBuffer(e.ARRAY_BUFFER,i);let r=[2,4,4,4,4],a=0;r.forEach((s,o)=>{e.enableVertexAttribArray(o),e.vertexAttribPointer(o,s,e.FLOAT,!1,w*4,a*4),a+=s})}function x(e,t){let i=Number.parseFloat(e);return Number.isFinite(i)?i:t}function re(e,t){let i=1;for(let r=e;r&&i>0;r=r.parentElement)i*=x(t.getComputedStyle(r).opacity,1);return i}var Te=class{constructor(e){this.doc=e,this.view=e.defaultView,this.root=e.documentElement,this.glass=e.getElementsByClassName(y),this.backdrop=q(this.view),this.reduceQuery=typeof this.view.matchMedia=="function"?this.view.matchMedia(Ee):null,this.reduceQuery?.addEventListener("change",this.reconcile),this.view.addEventListener(G,this.onBackdrop),this.view.addEventListener("cmux-theme",this.onTheme),this.rootWatch=new MutationObserver(this.reconcile),this.rootWatch.observe(this.root,{attributes:!0,attributeFilter:[D,B,N,Q,"data-cmux-motion","data-reduce-transparency"]}),this.mutations=new MutationObserver(this.onMutations),this.reconcile()}doc;view;root;glass;reduceQuery;mode="plain";backdrop;capable=!0;armed=!1;running=!1;canvas=null;gpu=null;image=null;imageKey=null;textureReady=!1;textureSize=[1,1];surfaces=new WeakMap;observed=new Set;resizeObserver=null;mutations;rootWatch;width=0;height=0;dpr=1;frame=0;stable=0;hot=!1;needsDraw=!0;current=new Float32Array(C*T*w);next=new Float32Array(C*T*w);currentCount=-1;clip=new Float64Array(4);tint={r:0,g:0,b:0,a:0};surface={r:0,g:0,b:0,a:0};ink={r:0,g:0,b:0,a:1};veil={r:0,g:0,b:0,a:1};engineArm=j(be);engine=!1;held=!1;filteredBlur=Number.NaN;light=new ge(()=>this.invalidate());draws=0;rects=0;state(){return{mode:this.mode,armed:this.armed,running:this.running,drawing:this.drawing(),draws:this.draws,rects:this.rects,engine:this.running&&this.gpu?.engine===!0,prefilterRuns:this.gpu?.prefilter?.runs??0}}drawCost(e){let t=this.gpu;if(!this.drawing()||!t)return null;let i=this.measure(),r=this.current;this.current=this.next,this.next=r,this.currentCount=i;let a=new Uint8Array(4),s=performance.now();for(let o=0;o<e;o++)this.draw();return t.gl.readPixels(0,0,1,1,t.gl.RGBA,t.gl.UNSIGNED_BYTE,a),(performance.now()-s)/e}drawing(){return this.running&&this.textureReady&&this.gpu!==null}reconcile=()=>{this.mode=H(this.root.getAttribute(D),this.root.hasAttribute("data-reduce-transparency")||this.reduceQuery?.matches===!0);let e=this.capable&&this.mode!=="plain"&&!this.root.hasAttribute(B)&&!this.root.hasAttribute(N)&&this.backdrop.image!==null&&this.backdrop.rect!==null,t=e&&(this.engineArm==="on"||this.root.hasAttribute(Q));if(this.held=_e(this.root,this.view),this.running&&t!==this.engine&&this.stop(),this.engine=t,this.running&&this.gpu?.engine&&(this.held?this.light.detach():this.light.attach(this.doc)),e!==this.armed&&(this.armed=e,e?this.mutations.observe(this.root,{childList:!0,subtree:!0,attributes:!0,attributeFilter:["class","style"]}):this.mutations.disconnect()),!e){this.stop(),this.image=null,this.imageKey=null;return}this.glass.length>0?(this.loadImage(),this.start()):this.stop(),this.markAllStale(),this.invalidate()};onBackdrop=()=>{this.backdrop=q(this.view),this.running&&this.readColors(),this.running&&this.gpu?.engine&&this.backdrop.blur!==this.filteredBlur&&this.uploadTexture(),this.needsDraw=!0,this.reconcile()};onTheme=()=>{this.running&&(this.readColors(),this.markAllStale(),this.invalidate())};onMutations=e=>{if(!this.running){this.glass.length>0&&this.reconcile();return}if(this.glass.length===0){this.stop();return}for(let t of e){if(t.type==="childList"){let r=t.target.children;for(let a=0;r&&a<r.length;a++){let s=r[a];s.classList.contains(y)&&this.markStale(s)}continue}if(t.type!=="attributes"||t.attributeName!=="class")continue;let i=t.target;i.classList.contains(y)?this.markStale(i):i.getElementsByClassName(y).length>0&&this.markAllStale()}this.invalidate()};onScroll=()=>this.invalidate();onMotion=()=>{this.hot=!0,this.invalidate()};onResize=()=>{this.resize(),this.invalidate()};onContextLost=e=>{e.target===this.canvas&&(e.preventDefault(),this.gpu=null,this.textureReady=!1,this.root.removeAttribute(L))};onContextRestored=()=>{this.canvas&&(this.gpu=X(this.canvas,this.engine),this.filteredBlur=Number.NaN,this.uploadTexture(),this.invalidate())};start(){if(this.running)return;let e=this.doc.createElement("canvas");e.setAttribute("aria-hidden","true"),e.dataset.cmuxGlassLens="",e.style.cssText="position:fixed;inset:0;width:100%;height:100%;z-index:var(--layer-backdrop, -1);pointer-events:none;contain:strict;";let t=X(e,this.engine);if(!t){this.capable=!1,this.reconcile();return}this.canvas=e,this.gpu=t,e.addEventListener("webglcontextlost",this.onContextLost),e.addEventListener("webglcontextrestored",this.onContextRestored),this.root.append(e),this.running=!0,this.surfaces=new WeakMap,this.resizeObserver=new ResizeObserver(i=>{for(let r of i)this.markStale(r.target);this.invalidate()}),this.doc.addEventListener("scroll",this.onScroll,{capture:!0,passive:!0}),this.view.addEventListener("resize",this.onResize),this.doc.addEventListener("transitionrun",this.onMotion,{capture:!0,passive:!0}),this.doc.addEventListener("animationstart",this.onMotion,{capture:!0,passive:!0}),t.engine&&!this.held&&this.light.attach(this.doc),this.readColors(),this.resize(),this.uploadTexture()}stop(){this.running&&(this.running=!1,this.frame&&this.view.cancelAnimationFrame(this.frame),this.frame=0,this.doc.removeEventListener("scroll",this.onScroll,{capture:!0}),this.view.removeEventListener("resize",this.onResize),this.doc.removeEventListener("transitionrun",this.onMotion,{capture:!0}),this.doc.removeEventListener("animationstart",this.onMotion,{capture:!0}),this.resizeObserver?.disconnect(),this.resizeObserver=null,this.observed.clear(),this.light.detach(),this.gpu?.prefilter?.release(),this.filteredBlur=Number.NaN,this.root.removeAttribute(J),this.canvas?.removeEventListener("webglcontextlost",this.onContextLost),this.canvas?.removeEventListener("webglcontextrestored",this.onContextRestored),this.gpu?.gl.getExtension("WEBGL_lose_context")?.loseContext(),this.gpu=null,this.textureReady=!1,this.canvas?.remove(),this.canvas=null,this.currentCount=-1,this.root.removeAttribute(L))}loadImage(){let{image:e,key:t}=this.backdrop,i=t??e;if(!e||i===this.imageKey)return;this.imageKey=i,this.textureReady=!1;let r=new Image;r.decoding="async",r.src=e;let a=()=>{this.imageKey===i&&(this.image=r,this.uploadTexture(),this.invalidate())};r.decode().then(a,()=>{this.imageKey===i&&(this.image=null)})}uploadTexture(){let e=this.gpu,t=this.image;if(!e||!t||!t.naturalWidth)return;let i=O(Math.min(t.naturalWidth,M),M),r=O(Math.min(t.naturalHeight,M),M),a=this.doc.createElement("canvas");a.width=i,a.height=r;let s=a.getContext("2d");if(!s)return;s.imageSmoothingQuality="high",s.drawImage(t,0,0,i,r);let{gl:o}=e;if(o.bindTexture(o.TEXTURE_2D,e.texture),o.pixelStorei(o.UNPACK_PREMULTIPLY_ALPHA_WEBGL,!1),o.texImage2D(o.TEXTURE_2D,0,o.RGBA,o.RGBA,o.UNSIGNED_BYTE,a),o.texParameteri(o.TEXTURE_2D,o.TEXTURE_MIN_FILTER,o.LINEAR_MIPMAP_LINEAR),o.texParameteri(o.TEXTURE_2D,o.TEXTURE_MAG_FILTER,o.LINEAR),o.texParameteri(o.TEXTURE_2D,o.TEXTURE_WRAP_S,o.CLAMP_TO_EDGE),o.texParameteri(o.TEXTURE_2D,o.TEXTURE_WRAP_T,o.CLAMP_TO_EDGE),o.generateMipmap(o.TEXTURE_2D),a.width=0,this.textureSize=[i,r],e.prefilter&&this.backdrop.rect){let n=this.backdrop.blur*i/this.backdrop.rect.width,l=e.prefilter.run(e.texture,i,r,n);e.sampled=l.texture,this.textureSize=l.size,this.filteredBlur=this.backdrop.blur,ue(o,e.program,e.buffer),this.root.setAttribute(J,"")}this.textureReady=!0,this.needsDraw=!0,this.root.setAttribute(L,"")}readColors(){let e=this.doc.createElement("span");e.style.cssText="position:absolute;width:0;height:0;visibility:hidden;pointer-events:none",this.root.append(e);let t=i=>(e.style.backgroundColor="",e.style.backgroundColor=i,V(this.view.getComputedStyle(e).backgroundColor)??{r:0,g:0,b:0,a:0});this.tint=t(this.backdrop.tint||"transparent"),this.surface=t("var(--cmux-surface-background, transparent)"),this.ink=t("var(--cmux-text, CanvasText)"),this.veil=t("var(--glass-surface, Canvas)"),e.remove(),this.needsDraw=!0}resize(){if(!this.canvas)return;this.width=this.root.clientWidth||this.view.innerWidth,this.height=this.root.clientHeight||this.view.innerHeight,this.dpr=Math.min(2,Math.max(1,this.view.devicePixelRatio||1));let e=Math.max(1,Math.round(this.width*this.dpr)),t=Math.max(1,Math.round(this.height*this.dpr));this.canvas.width!==e&&(this.canvas.width=e),this.canvas.height!==t&&(this.canvas.height=t),this.needsDraw=!0}markStale(e){let t=this.surfaces.get(e);t&&(t.stale=!0)}markAllStale(){this.surfaces=new WeakMap}invalidate(){this.stable=0,this.running&&!this.frame&&(this.frame=this.view.requestAnimationFrame(this.tick))}refresh(e,t){let i=this.view.getComputedStyle(e),r=i.getPropertyValue("--glass-join").trim(),a=r==="top"||r==="both",s=r==="bottom"||r==="both",o=a&&s?"0px":a?i.borderBottomLeftRadius:i.borderTopLeftRadius,n=t??{radius:0,radiusFraction:0,joinTop:!1,joinBottom:!1,refraction:0,blur:0,dispersion:0,gloss:0,magnify:0,opacity:1,visible:!0,clippers:[],stale:!1,cx:Number.NaN,cy:Number.NaN,energy:0};n.joinTop=a,n.joinBottom=s,n.radiusFraction=o.endsWith("%")?x(o,0)/100:0,n.radius=n.radiusFraction?0:x(o,0),n.refraction=Math.max(0,x(i.getPropertyValue("--glass-refraction"),14)),n.blur=Math.max(0,x(i.getPropertyValue("--glass-blur"),6)),n.dispersion=this.mode==="spectrum"?Math.max(0,x(i.getPropertyValue("--glass-dispersion"),0)):0,n.gloss=Math.min(1,Math.max(0,x(i.getPropertyValue("--glass-gloss"),0))),n.magnify=Math.min(.2,Math.max(0,x(i.getPropertyValue("--glass-magnify"),0))),n.visible=i.visibility!=="hidden"&&i.display!=="none",n.clippers.length=0;let l=i.position==="fixed";for(let h=e.parentElement;h&&!l&&!(h===this.doc.body||h===this.root);h=h.parentElement){let u=this.view.getComputedStyle(h);(u.overflowX!=="visible"||u.overflowY!=="visible")&&n.clippers.push(h),l=u.position==="fixed"}return n.opacity=re(e,this.view),n.stale=!1,this.surfaces.set(e,n),this.observed.has(e)||(this.observed.add(e),this.resizeObserver?.observe(e)),n}measure(){let e=this.next,t=this.clip,i=this.width,r=this.height,a=0;for(let s=0;s<this.glass.length&&a<C;s++){let o=this.glass[s],n=this.surfaces.get(o);if(!n||n.stale?n=this.refresh(o,n):this.hot&&(n.opacity=re(o,this.view)),!n.visible||n.opacity<=.002)continue;let l=o.getBoundingClientRect();if(l.width<=0||l.height<=0||l.right+_<0||l.bottom+_<0||l.left-_>i||l.top-_>r)continue;t[0]=0,t[1]=0,t[2]=i,t[3]=r;let h=!0;for(let d=0;d<n.clippers.length&&h;d++){let g=n.clippers[d].getBoundingClientRect();t[0]=Math.max(t[0],g.left),t[1]=Math.max(t[1],g.top),t[2]=Math.min(t[2],g.right),t[3]=Math.min(t[3],g.bottom),h=t[2]>t[0]&&t[3]>t[1]}let u=l.top,m=l.bottom;if(n.joinTop&&(u-=te,t[1]=Math.max(t[1],l.top)),n.joinBottom&&(m+=te,t[3]=Math.min(t[3],l.bottom)),h=h&&t[3]>t[1],!h)continue;let v=n.radiusFraction?n.radiusFraction*Math.min(l.width,l.height):n.radius;if(this.engine){let d=l.left+l.width/2,g=l.top+l.height/2,z=Number.isNaN(n.cx)||this.held?0:Math.hypot(d-n.cx,g-n.cy);n.energy=this.held?0:ve(n.energy,z),n.energy<.01?n.energy=0:this.needsDraw=!0,n.cx=d,n.cy=g}let p=Math.max(0,l.left-_),A=Math.max(0,u-_),U=Math.min(i,l.right+_),P=Math.min(r,m+_),c=a*T*w;for(let d=0;d<T;d++){let g=d===1||d===4||d===5,z=d===2||d===3||d===5;e[c++]=g?U:p,e[c++]=z?P:A,e[c++]=l.left,e[c++]=u,e[c++]=l.width,e[c++]=m-u,e[c++]=t[0],e[c++]=t[1],e[c++]=t[2],e[c++]=t[3],e[c++]=v,e[c++]=n.refraction,e[c++]=n.blur,e[c++]=n.dispersion,e[c++]=Math.min(1,n.opacity),e[c++]=n.gloss,e[c++]=n.magnify,e[c++]=n.energy}a++}return a}tick=()=>{if(this.frame=0,!this.running)return;let e=this.measure();this.engine&&this.light.step()&&(this.needsDraw=!0);let t=e!==this.currentCount;if(!t){let i=e*T*w;for(let r=0;r<i;r++)if(this.next[r]!==this.current[r]){t=!0;break}}if(t){let i=this.current;this.current=this.next,this.next=i,this.currentCount=e}if((t||this.needsDraw)&&this.drawing())this.draw(),this.stable=0;else if(++this.stable>=xe){this.hot=!1,this.prune();return}this.frame=this.view.requestAnimationFrame(this.tick)};prune(){for(let e of this.observed)e.isConnected||(this.observed.delete(e),this.resizeObserver?.unobserve(e))}draw(){let e=this.gpu,{gl:t,uniforms:i}=e,r=this.backdrop.rect;if(this.needsDraw=!1,this.draws++,this.rects=this.currentCount,t.viewport(0,0,t.drawingBufferWidth,t.drawingBufferHeight),t.clearColor(0,0,0,0),t.clear(t.COLOR_BUFFER_BIT),this.currentCount<=0)return;if(t.bindBuffer(t.ARRAY_BUFFER,e.buffer),t.bufferSubData(t.ARRAY_BUFFER,0,this.current),t.uniform2f(i.u_view,this.width,this.height),t.uniform4f(i.u_art,r.x,r.y,r.width,r.height),t.uniform2f(i.u_texSize,this.textureSize[0],this.textureSize[1]),t.uniform1f(i.u_artBlur,this.backdrop.blur),t.uniform4f(i.u_tint,this.tint.r/255,this.tint.g/255,this.tint.b/255,this.tint.a),t.uniform4f(i.u_surface,this.surface.r/255,this.surface.g/255,this.surface.b/255,this.surface.a),t.uniform1f(i.u_dpr,this.dpr),e.engine){let[s,o,n]=this.light.value;t.bindTexture(t.TEXTURE_2D,e.sampled),t.uniform3f(i.u_veil,this.veil.r/255,this.veil.g/255,this.veil.b/255),t.uniform3f(i.u_ink,this.ink.r/255,this.ink.g/255,this.ink.b/255),t.uniform1f(i.u_adapt,fe),t.uniform1f(i.u_ior,pe),t.uniform3f(i.u_pointer,s,o,this.held?0:n)}let a=this.currentCount*T;t.uniform1f(i.u_pass,0),t.drawArrays(t.TRIANGLES,0,a),t.uniform1f(i.u_pass,1),t.drawArrays(t.TRIANGLES,0,a)}},F=new WeakMap;function it(e=document){let t=e.defaultView;!t||F.has(e)||(W(t),!(typeof MutationObserver!="function"||typeof ResizeObserver!="function")&&F.set(e,new Te(e)))}function rt(e=document,t=60){return F.get(e)?.drawCost(t)??null}function at(e=document){return F.get(e)?.state()??null}export{rt as glassLensDrawCost,at as glassLensState,tt as glassShaderSources,it as installGlassLens};
